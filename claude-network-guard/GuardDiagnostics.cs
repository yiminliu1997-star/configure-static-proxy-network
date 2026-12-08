using System;
using System.IO;
using System.Text;
using System.Diagnostics;
using System.Collections.Generic;
using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

namespace ClaudeGuard {
 // Observations never update a safety heartbeat. Only application threads mark real progress.
 public sealed class GuardOperation : IDisposable {
  internal GuardOperation Previous;
  internal readonly int ThreadId;
  internal readonly long Serial;
  internal readonly DateTime Start=DateTime.UtcNow;
  internal readonly Stopwatch Timer=Stopwatch.StartNew();
  internal readonly string Step,Resource,TargetName;
  internal readonly int TargetPid;
  internal int Reported,AttributionScheduled;
  internal GuardOperation(string step,string resource,int pid,string name,GuardOperation previous,long serial){
   ThreadId=GuardTrace.ThreadId();Serial=serial;Previous=previous;Step=step;Resource=resource;TargetPid=pid;TargetName=name;
  }
  public void Dispose(){GuardTrace.End(this);}
 }
 public static class GuardTrace {
  [DllImport("kernel32.dll")]static extern uint GetCurrentThreadId();
  internal static int ThreadId(){return (int)GetCurrentThreadId();}
  static readonly int pid=Process.GetCurrentProcess().Id;
  static readonly string name=Process.GetCurrentProcess().ProcessName;
  static readonly object init=new object();
  static string root,role,run;
  static Mutex stallJournal;
  static readonly ConcurrentDictionary<int,GuardOperation> active=new ConcurrentDictionary<int,GuardOperation>();
  [ThreadStatic]static GuardOperation current;
  [ThreadStatic]static string lastDetail;
  public static string LastDetail{get{return lastDetail;}}
  public static string SlowStep(int thread){GuardOperation op;return active.TryGetValue(thread,out op)&&op.Timer.ElapsedMilliseconds>=2000?Describe(op):null;}
  static string Describe(GuardOperation op){return op.Step+(String.IsNullOrEmpty(op.Resource)?"":" | "+op.Resource)+(op.TargetPid>0?" | "+op.TargetName+" PID "+op.TargetPid:"");}
  static long serial;static int attributionBusy;
  sealed class Journal {
   public readonly ConcurrentQueue<Entry> Items=new ConcurrentQueue<Entry>();
   public readonly AutoResetEvent Ready=new AutoResetEvent(false);
   public int Queued,Dropped;
  }
  static readonly Journal events=new Journal(),stalls=new Journal();
  sealed class Entry {public string File;public object Value;}
  public static void Initialize(string directory,string component,string identity){
   lock(init){
    if(root!=null)return;
    root=directory;role=component;run=identity;
    using(var hash=System.Security.Cryptography.SHA256.Create()){
     string key=BitConverter.ToString(hash.ComputeHash(Encoding.UTF8.GetBytes(Path.GetFullPath(root).ToUpperInvariant()))).Replace("-","");
     stallJournal=new Mutex(false,@"Local\ClaudeGuard.Stalls."+key);
    }
    new Thread(()=>Writer(events)){IsBackground=true,Name="Guard event writer"}.Start();
    new Thread(()=>Writer(stalls)){IsBackground=true,Name="Guard stall journal"}.Start();
    new Thread(Observe){IsBackground=true,Name="Guard stall observer"}.Start();
   }
  }
  public static GuardOperation Begin(string step,string resource,int targetPid,string targetName){
   if(root==null)return null;
   var op=new GuardOperation(step,resource,targetPid,targetName,current,Interlocked.Increment(ref serial));
   active[op.ThreadId]=op;current=op;lastDetail=Describe(op);return op;
  }
  public static void Phase(string step,string resource,int targetPid,string targetName){
   Finish();Begin(step,resource,targetPid,targetName);
  }
  public static void Finish(){while(current!=null)current.Dispose();}
  internal static void End(GuardOperation op){
   if(current!=op)return;
   op.Timer.Stop();current=op.Previous;
   if(current==null){GuardOperation ignored;active.TryRemove(op.ThreadId,out ignored);}else active[op.ThreadId]=current;
   if(op.Timer.ElapsedMilliseconds>=2000)Record(op,"completed",null,null);
  }
  public static string CurrentStep {get{return current==null?"":current.Step;}}
  public static bool Enabled {get{return root!=null;}}
  static System.Reflection.Assembly inventoryAssembly;
  public static void BindInventory(System.Reflection.Assembly assembly){
   lock(init){
    if(inventoryAssembly!=null)return;inventoryAssembly=assembly;
    AppDomain.CurrentDomain.AssemblyResolve+=(sender,args)=>args.Name==assembly.FullName?assembly:null;
   }
  }
  public static void Event(string kind,string message){
   if(root==null)return;
   var op=current;
   Put("events-"+pid+".jsonl",new{At=DateTime.UtcNow.ToString("o"),Kind=kind,Message=message,Role=role,Pid=pid,ProcessName=name,RunId=run,Step=op==null?null:op.Step,Resource=op==null?null:op.Resource});
  }
  public static void Flush(int milliseconds){var timer=Stopwatch.StartNew();while((Volatile.Read(ref events.Queued)>0||Volatile.Read(ref stalls.Queued)>0)&&timer.ElapsedMilliseconds<milliseconds)Thread.Sleep(10);}
  static void Put(string file,object value){
   Journal journal=file=="stalls.jsonl"?stalls:events;
   if(Interlocked.Increment(ref journal.Queued)>512){Interlocked.Decrement(ref journal.Queued);Interlocked.Increment(ref journal.Dropped);return;}
   journal.Items.Enqueue(new Entry{File=file,Value=value});journal.Ready.Set();
  }
  static void Append(string file,object value){
   bool owned=false;
   try{
    if(file=="stalls.jsonl"){try{owned=stallJournal.WaitOne(750);}catch(AbandonedMutexException){owned=true;}if(!owned)throw new IOException("Stall journal is busy");}
    AppendLine(file,value);
   }finally{if(owned)stallJournal.ReleaseMutex();}
  }
  static void AppendLine(string file,object value){
   string path=Path.Combine(root,file);
   if(File.Exists(path) && new FileInfo(path).Length>=2097152){
    string previous=path+".previous";if(File.Exists(previous))File.Delete(previous);File.Move(path,previous);
   }
   using(var stream=new FileStream(path,FileMode.Append,FileAccess.Write,FileShare.ReadWrite|FileShare.Delete))
   using(var writer=new StreamWriter(stream,new UTF8Encoding(false)))writer.WriteLine(Data.Json(value));
  }
  static void Writer(Journal journal){
   for(;;){
    Entry e;
    if(!journal.Items.TryPeek(out e)){journal.Ready.WaitOne(500);continue;}
    try{
     Append(e.File,e.Value);journal.Items.TryDequeue(out e);Interlocked.Decrement(ref journal.Queued);
     int lost=Interlocked.Exchange(ref journal.Dropped,0);
     if(lost>0)Event("diagnostic-overflow","Dropped "+lost+" diagnostic events while the journal was unavailable");
    }catch(Exception){Thread.Sleep(250);}
   }
  }
  static void Record(GuardOperation op,string phase,object wait,object owners,string waitStatus=null){
   Put("stalls.jsonl",new{At=DateTime.UtcNow.ToString("o"),Kind="slow-operation",Phase=phase,Role=role,Pid=pid,ProcessName=name,ThreadId=op.ThreadId,RunId=run,Operation=op.Serial,StartedUtc=op.Start.ToString("o"),Step=op.Step,ParentStep=op.Previous==null?null:op.Previous.Step,Resource=op.Resource,TargetPid=op.TargetPid>0?(int?)op.TargetPid:null,TargetProcess=op.TargetName,ElapsedMs=op.Timer.ElapsedMilliseconds,WaitChainStatus=waitStatus,WaitChainOwners=wait,FileUsers=owners});
  }
  static readonly ConcurrentDictionary<string,GuardOperation> sharing=new ConcurrentDictionary<string,GuardOperation>(StringComparer.OrdinalIgnoreCase);
  internal static void TrackFileAccess(string step,string path,Exception error){
   if(root==null)return;
   string key=step+"|"+path;GuardOperation op;
   if(error==null || !(error is IOException) || ((error.HResult&65535)!=32&&(error.HResult&65535)!=33)){
    if(sharing.TryRemove(key,out op)){op.Timer.Stop();if(op.Reported!=0)Record(op,"completed",null,null);}
    return;
   }
   op=sharing.GetOrAdd(key,k=>new GuardOperation(step,path,0,null,null,Interlocked.Increment(ref serial)));
   if(op.Timer.ElapsedMilliseconds<2000||Interlocked.Exchange(ref op.Reported,1)!=0)return;
   Record(op,"waiting",null,null,"Windows sharing violation");
   Task.Run(()=>{try{Record(op,"attribution",null,FileUsers(path),"Windows sharing violation; file users are candidates");}catch(Exception){Record(op,"attribution-unavailable",null,null);}});
  }
  static void Observe(){
   for(;;){
    Thread.Sleep(250);
    foreach(var op in active.Values){
     if(op.Timer.ElapsedMilliseconds<2000)continue;
     if(Interlocked.Exchange(ref op.Reported,1)==0)Record(op,"waiting",null,null);
     if(op.AttributionScheduled!=0 || Interlocked.CompareExchange(ref attributionBusy,1,0)!=0)continue;
     op.AttributionScheduled=1;
     var observed=op;
     Task.Run(()=>{try{
      GuardOperation check;
      if(!active.TryGetValue(observed.ThreadId,out check)||check!=observed)return;
      string status;object chain=WaitOwners(observed.ThreadId,out status);
      object users=null;
      if(active.TryGetValue(observed.ThreadId,out check)&&check==observed && !String.IsNullOrEmpty(observed.Resource) && Path.IsPathRooted(observed.Resource))
       users=FileUsers(observed.Resource);
      Record(observed,"attribution",chain,users,status);
     }catch(Exception){Record(observed,"attribution-unavailable",null,null);}finally{Volatile.Write(ref attributionBusy,0);}});
    }
   }
  }
  [DllImport("advapi32.dll")]static extern IntPtr OpenThreadWaitChainSession(uint flags,IntPtr callback);
  [DllImport("advapi32.dll")]static extern void CloseThreadWaitChainSession(IntPtr session);
  [StructLayout(LayoutKind.Explicit,Size=280)]struct WaitNode {
   [FieldOffset(0)]public int Type;[FieldOffset(4)]public int Status;
   [FieldOffset(8)]public int Pid;[FieldOffset(12)]public int Tid;
  }
  [DllImport("advapi32.dll",SetLastError=true)]static extern bool GetThreadWaitChain(IntPtr session,UIntPtr context,uint flags,int thread,ref int count,[Out]WaitNode[] nodes,out bool cycle);
  static string NameOf(int id){try{using(var p=Process.GetProcessById(id))return p.ProcessName;}catch{return null;}}
  static object WaitOwners(int thread,out string status){
   status="Session unavailable";
   var owners=new List<object>();IntPtr s=OpenThreadWaitChainSession(0,IntPtr.Zero);if(s==IntPtr.Zero)return owners;
   try{
    int count=16;var nodes=new WaitNode[count];bool cycle;
    if(GetThreadWaitChain(s,UIntPtr.Zero,1,thread,ref count,nodes,out cycle)){
     var kinds=new List<string>();for(int i=0;i<count&&i<nodes.Length;i++)kinds.Add(nodes[i].Type+"/"+nodes[i].Status);
     status="Windows wait nodes (type/status): "+String.Join(",",kinds.ToArray());
     for(int n=1;n<count && n<nodes.Length;n++)if(nodes[n].Type==8 && nodes[n].Pid>0)owners.Add(new{Pid=nodes[n].Pid,ProcessName=NameOf(nodes[n].Pid),ThreadId=nodes[n].Tid});
    }else status="Win32 "+Marshal.GetLastWin32Error();
   }finally{CloseThreadWaitChainSession(s);}return owners;
  }
  [StructLayout(LayoutKind.Sequential)]struct UniqueProcess {public int Pid;public System.Runtime.InteropServices.ComTypes.FILETIME Start;}
  [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]struct RmProcess {
   public UniqueProcess Process;[MarshalAs(UnmanagedType.ByValTStr,SizeConst=256)]public string App;
   [MarshalAs(UnmanagedType.ByValTStr,SizeConst=64)]public string Service;public int Type;public uint Status,Session;public int Restartable;
  }
  [DllImport("rstrtmgr.dll",CharSet=CharSet.Unicode)]static extern int RmStartSession(out uint session,uint flags,StringBuilder key);
  [DllImport("rstrtmgr.dll",CharSet=CharSet.Unicode)]static extern int RmRegisterResources(uint session,uint files,string[] paths,uint applications,IntPtr apps,uint services,IntPtr names);
  [DllImport("rstrtmgr.dll")]static extern int RmGetList(uint session,out uint needed,ref uint count,[In,Out]RmProcess[] processes,ref uint reasons);
  [DllImport("rstrtmgr.dll")]static extern int RmEndSession(uint session);
  static object FileUsers(string path){
   var users=new List<object>();uint session;
   if(RmStartSession(out session,0,new StringBuilder(33))!=0)return users;
   try{
    if(RmRegisterResources(session,1,new[]{path},0,IntPtr.Zero,0,IntPtr.Zero)!=0)return users;
    uint needed,count=0,reasons=0;
    if(RmGetList(session,out needed,ref count,null,ref reasons)!=234 || needed==0 || needed>256)return users;
    var processes=new RmProcess[needed];count=needed;
    if(RmGetList(session,out needed,ref count,processes,ref reasons)==0)for(int n=0;n<count;n++)users.Add(new{Pid=processes[n].Process.Pid,ProcessName=NameOf(processes[n].Process.Pid)});
   }finally{RmEndSession(session);}return users;
  }
 }
}

using System;
using System.IO;
using System.Collections.Generic;
using System.Diagnostics;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Net;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;

namespace ClaudeGuard {
 public sealed class FileReading{
  public bool Seen,Present; public string Json,Error;public long Revision;public DateTime Checked;
 }
 // Each path has an independent read. A slow primary gets one concurrent retry; a late read never overwrites a newer result.
 public sealed class GuardFiles {
  sealed class Slot { public FileReading Value=new FileReading();public long Issued,Accepted,Started;public int Running; }
  readonly Dictionary<string,Slot> slots=new Dictionary<string,Slot>(StringComparer.OrdinalIgnoreCase);
  readonly Stopwatch clock=Stopwatch.StartNew();
  public Dictionary<string,object> CachedJson(string path){
   var reading=Poll(path,true);
   return String.IsNullOrEmpty(reading.Json)?null:Data.Parse(reading.Json);
  }
  public FileReading Poll(string path,bool content){
   string key=(content?"json|":"exists|")+path;Slot slot;
   lock(slots){if(!slots.TryGetValue(key,out slot)){slot=new Slot();slots[key]=slot;}}
   lock(slot){
    long now=clock.ElapsedMilliseconds;
    if(slot.Issued==0 || (slot.Running==0 && now-slot.Started>=250) || (slot.Running==1 && now-slot.Started>=2000)){
     long ticket=++slot.Issued;slot.Running++;slot.Started=now;
     Task.Run(()=>Read(slot,ticket,path,content));
    }
    return slot.Value;
   }
  }
  static void Read(Slot slot,long ticket,string path,bool content){
   var value=new FileReading();bool existed=false;Exception error=null;
   using(GuardTrace.Begin(content?"Read state JSON":"Read control flag",path,0,null)){
    try{
     if(content){File.GetAttributes(path);existed=true;using(var f=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete)){
      existed=true;if(f.Length>2097152)throw new InvalidDataException("State file exceeds 2 MiB");
      using(var r=new StreamReader(f,Encoding.UTF8))value.Json=r.ReadToEnd();
     }Data.Parse(value.Json);}
     else{File.GetAttributes(path);existed=true;}
     value.Seen=true;value.Present=true;
    }catch(FileNotFoundException){value.Seen=true;}catch(DirectoryNotFoundException){value.Seen=true;}
     catch(Exception e){error=e;value.Error=e.GetType().Name+": "+e.Message;}
   }
   GuardTrace.TrackFileAccess(content?"Read state JSON":"Read control flag",path,error);
   lock(slot){slot.Running--;if(ticket<=slot.Accepted)return;slot.Accepted=ticket;
    if(value.Error!=null){var old=slot.Value;value.Seen=old.Seen;value.Present=existed||old.Present;value.Json=old.Json;value.Checked=old.Checked;}
    else value.Checked=DateTime.UtcNow;
    value.Revision=ticket;slot.Value=value;
   }
  }
  public void Invalidate(string path){lock(slots){slots.Remove("json|"+path);slots.Remove("exists|"+path);}}
 }

 // Only this worker claims or acknowledges a durable manual command. The monitor only exchanges memory.
 public sealed class GuardCommands:IDisposable {
  readonly string inbox,pending;
  readonly object gate=new object();readonly AutoResetEvent wake=new AutoResetEvent(false);
  string current;bool ack;volatile bool closed;
  public GuardCommands(string directory){
   inbox=Path.Combine(directory,"command.json");pending=Path.Combine(directory,"command.pending.json");
   new Thread(Run){IsBackground=true,Name="Guard control inbox"}.Start();
  }
  public string Poll(){lock(gate)return ack?null:current;}
  public void Acknowledge(){lock(gate){if(current!=null)ack=true;}wake.Set();}
  public void Dispose(){closed=true;wake.Set();}
  static bool Exists(string path){
   try{File.GetAttributes(path);return true;}
   catch(FileNotFoundException){return false;}catch(DirectoryNotFoundException){return false;}
  }
  void Run(){
   string previousError=null;
   try{while(!closed){
    bool remove,has;lock(gate){remove=ack;has=current!=null;}
    string step="Check pending manual command",path=pending;
    try{
     if(remove){
      step="Acknowledge manual command";
      using(GuardTrace.Begin(step,path,0,null))File.Delete(pending);
      lock(gate){current=null;ack=false;}
     }else if(!has){
      bool found;using(GuardTrace.Begin(step,path,0,null))found=Exists(pending);
      if(!found){
       step="Check manual command inbox";path=inbox;
       using(GuardTrace.Begin(step,path,0,null))found=Exists(inbox);
       if(found){step="Claim manual command";using(GuardTrace.Begin(step,path,0,null))File.Move(inbox,pending);}
      }
      if(found){
       path=pending;step="Read pending manual command";string raw;
       using(GuardTrace.Begin(step,path,0,null)){
        using(var f=new FileStream(pending,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete)){
         if(f.Length>65536)raw="";else using(var r=new StreamReader(f,Encoding.UTF8))raw=r.ReadToEnd();
        }
       }
       bool valid=false;
       try{string action=Data.Text(Data.Parse(raw),"Action");valid=action.Equals("check",StringComparison.OrdinalIgnoreCase)||action.Equals("lock",StringComparison.OrdinalIgnoreCase)||action.Equals("unlock",StringComparison.OrdinalIgnoreCase);}catch(ArgumentException){}catch(InvalidOperationException){}catch(InvalidCastException){}
       if(valid){lock(gate)current=raw;}
       else{step="Retain malformed manual command";using(GuardTrace.Begin(step,path,0,null))File.Move(pending,pending+".invalid-"+Guid.NewGuid().ToString("N"));Data.Log("command-read-warning","Invalid manual command retained");}
      }
     }
     GuardTrace.TrackFileAccess(step,path,null);previousError=null;
    }catch(Exception e){
     GuardTrace.TrackFileAccess(step,path,e);string error=step+" | "+path+" | "+e.GetType().Name;
     if(error!=previousError){Data.Log("command-read-warning",error);previousError=error;}
    }
    wake.WaitOne(250);
   }}finally{wake.Dispose();}
  }
 }

 // The supervisor does not block on registry or socket enumeration. A definitive negative measurement is delivered immediately.
 internal sealed class ProxySampler {
  readonly Func<string> check;
  Task<string> active,retired;bool obsolete;long started,last=-1,unknown=-1;
  public ProxySampler(Func<string> measure){check=measure;}
  public void Reset(){
   if(active!=null){
    if(active.IsCompleted){if(active.IsFaulted){var ignored=active.Exception;}active=null;}
    else if(retired==null){retired=active;active=null;}
   }
   obsolete=active!=null;unknown=-1;last=-1;
  }
  void Launch(long now){obsolete=false;started=now;active=Task.Run(check);}
  public string Poll(long now){
   if(last>=0 && now-last>10000 && unknown>=0)unknown=now;
   last=now;
   if(retired!=null && retired.IsCompleted){if(retired.IsFaulted){var ignored=retired.Exception;}retired=null;}
   if(active==null){Launch(now);return null;}
   if(obsolete){
    if(active.IsCompleted||retired==null){
     if(!active.IsCompleted)retired=active;else if(active.IsFaulted){var ignored=active.Exception;}
     Launch(now);return null;
    }
    if(unknown<0){unknown=now;Data.Log("proxy-check-warning","Both previous measurements are still blocked; verifying current protection");}
    return now-unknown>=60000?"Proxy measurement unavailable after 60 observed seconds of verification":null;
   }
   if(active.IsCompleted){
    if(!active.IsFaulted&&!active.IsCanceled){
     string result=active.Result;if(unknown>=0)Data.Log("proxy-recovered","Independent proxy measurement available");
     unknown=-1;if(result==null)Launch(now);else active=null;return result;
    }
    string error=active.IsFaulted?active.Exception.GetBaseException().Message:"cancelled";
    if(unknown<0){unknown=now;Data.Log("proxy-check-warning","Proxy measurement unavailable; verifying again: "+error);}
    Launch(now);
   }else if(now-started>=10000 && unknown<0){
    unknown=now;Data.Log("proxy-check-warning","Proxy measurement stalled; starting independent verification");
    if(retired==null){retired=active;Launch(now);}
   }else if(unknown>=0 && now-started>=10000 && retired==null){retired=active;Launch(now);}
   return unknown>=0 && now-unknown>=60000?"Proxy measurement unavailable after 60 observed seconds of verification":null;
  }
 }

 public static class ProbeTools {
  [DllImport("kernel32.dll",SetLastError=true)]static extern Microsoft.Win32.SafeHandles.SafeProcessHandle OpenProcess(uint access,bool inherit,int id);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,ExactSpelling=true,SetLastError=true)]
  static extern bool QueryFullProcessImageNameW(Microsoft.Win32.SafeHandles.SafeProcessHandle handle,uint flags,StringBuilder buffer,ref int size);
  public static Process StartHealthProbe(string shell,string arguments,string errorPath){
   using(GuardTrace.Begin("Start full health probe",shell,0,null)){
    var info=new ProcessStartInfo(shell,arguments){UseShellExecute=false,CreateNoWindow=true,RedirectStandardError=true};
    var child=Process.Start(info);var errors=child.StandardError;int id=child.Id;
    Task.Run(()=>{try{using(errors){var tail=new StringBuilder();var chunk=new char[1024];int n;
     while((n=errors.Read(chunk,0,chunk.Length))>0){tail.Append(chunk,0,n);if(tail.Length>4096)tail.Remove(0,tail.Length-4096);}
     if(tail.Length>0){GuardTrace.Event("probe-stderr","powershell PID "+id+" wrote diagnostic output");Data.WriteRaw(errorPath,tail.ToString());}
    }}catch(Exception e){GuardTrace.Event("probe-stderr-warning","powershell PID "+id+" | "+e.GetType().Name);}});
    return child;
   }
  }
  public static string SocketOwnerImage(int id){
   using(var h=OpenProcess(0x1000,false,id)){
    if(h.IsInvalid)throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    var buffer=new StringBuilder(32768);int size=buffer.Capacity;
    if(!QueryFullProcessImageNameW(h,0,buffer,ref size))throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    return buffer.ToString(0,size);
   }
  }
  public static ProcessSnapshot Capture(string node,string code){
   using(GuardTrace.Begin("Inventory of running Claude applications",null,0,null)){
    GuardOperation target=null;
    try{return ProcessInventory.Capture(node,code,step=>{if(target!=null)target.Dispose();target=GuardTrace.Begin(step.Id<0?step.Name:"Query executable path",null,step.Id,step.Id<0?null:step.Name);});}
    finally{if(target!=null)target.Dispose();}
   }
  }
  public static void RegistryDiagnostics(string dir){
   Task.Run(()=>{string path=Path.Combine(dir,"registry-diagnostic.json");
    try{using(GuardTrace.Begin("Optional registry diagnostics",path,0,null)){
     if(File.GetLastWriteTimeUtc(path)>DateTime.UtcNow.AddMinutes(-10))return;
     using(var user=System.Security.Principal.WindowsIdentity.GetCurrent()){
      string sid=user.User.Value;const string edge=@"Software\Policies\Microsoft\Edge";
      var report=new Dictionary<string,object>{{"User",user.Name},{"Sid",sid},{"Is64Bit",Environment.Is64BitProcess}};
      using(var k=Microsoft.Win32.Registry.CurrentUser.OpenSubKey(edge))report["EdgeHKCU"]=k!=null;
      using(var k=Microsoft.Win32.Registry.Users.OpenSubKey(sid+"\\"+edge))report["EdgeHKU"]=k!=null;
      foreach(var v in new[]{Microsoft.Win32.RegistryView.Registry32,Microsoft.Win32.RegistryView.Registry64})
       using(var b=Microsoft.Win32.RegistryKey.OpenBaseKey(Microsoft.Win32.RegistryHive.CurrentUser,v))using(var k=b.OpenSubKey(edge))report[v.ToString()]=k!=null;
      Data.Write(path,report);
     }
    }}catch(Exception e){Data.Log("diagnostic-write-warning","Registry diagnostics: "+e.Message);}
   });
  }
 }
 internal static class QuickProtection{
  internal static void Check(Dictionary<string,object> cfg,IList<ImageMatch> running,bool locked,List<string> failures){
   string proxy=Watch.ProxySettingsFailure();if(proxy!=null)failures.Add(proxy);
   string manifest=Path.Combine(Data.Text(cfg,"RuntimeRoot"),@"EgressGuard\targets.json");
   Dictionary<string,object> doc;
   using(GuardTrace.Begin("Read protected executable manifest",manifest,0,null))doc=Data.Read(manifest);
   object[] targets=doc.ContainsKey("Targets")?doc["Targets"] as object[]:null;
   if(targets==null||targets.Length==0)throw new InvalidDataException("Protected executable manifest is empty");
   var covered=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
   foreach(var item in targets){
    var t=item as Dictionary<string,object>;string path=Data.Text(t,"Path");
    if(String.IsNullOrWhiteSpace(path))throw new InvalidDataException("Protected executable path is missing");
    covered.Add(path);
    using(GuardTrace.Begin("Read protected executable attributes",path,0,null)){
     try{File.GetAttributes(path);}catch(FileNotFoundException){failures.Add("Protected executable removed: "+path);}catch(DirectoryNotFoundException){failures.Add("Protected executable removed: "+path);}
    }
   }
   foreach(var p in running)if(!covered.Contains(p.Path))failures.Add("New Claude executable not covered: "+p.Path+" PID "+p.Id);
   using(GuardTrace.Begin("Read local listener ports","TCP 53, 12460, 18791",0,null)){
    var ports=new HashSet<int>();foreach(var ep in IPGlobalProperties.GetIPGlobalProperties().GetActiveTcpListeners())
     if(ep.Address.Equals(IPAddress.Loopback)||ep.Address.Equals(IPAddress.IPv6Loopback))ports.Add(ep.Port);
    foreach(int port in new[]{53,12460})if(!ports.Contains(port))failures.Add("Missing local listener "+port);
    if(!locked&&!ports.Contains(18791))failures.Add("Router listener missing");
   }
   using(GuardTrace.Begin("Read Windows firewall profile state","HNetCfg.FwPolicy2",0,null)){
    dynamic fw=Activator.CreateInstance(Type.GetTypeFromProgID("HNetCfg.FwPolicy2"));
    try{foreach(int profile in new[]{1,2,4})if(!(bool)fw.FirewallEnabled[profile])failures.Add("Windows firewall disabled (profile "+profile+")");}
    finally{Marshal.FinalReleaseComObject(fw);}
   }
  }
 }
}
namespace ClaudeGuard {
 public sealed class LatestFile {
  readonly string path;string latest;int sending;
  public LatestFile(string target){path=target;}
  public void Publish(string text){Volatile.Write(ref latest,text);if(Interlocked.CompareExchange(ref sending,1,0)==0)Task.Run((Action)Send);}
  void Send(){
   string item=null;bool warned=false;
   try{while((item=Interlocked.Exchange(ref latest,null))!=null){
    try{Data.WriteRaw(path,item);warned=false;}
    catch(Exception e){if(!warned){Data.Log("diagnostic-write-warning",path+": "+e.Message);warned=true;}
     Interlocked.CompareExchange(ref latest,item,null);Thread.Sleep(350);}
   }}
   finally{Volatile.Write(ref sending,0);if(Volatile.Read(ref latest)!=null&&Interlocked.CompareExchange(ref sending,1,0)==0)Task.Run((Action)Send);}
  }
 }
 // A healthy worker can deliver its scan even if the dashboard's copy is blocked on disk.
 public sealed class InventoryBox:IDisposable {
  const int Capacity=524288;
  System.IO.MemoryMappedFiles.MemoryMappedFile map;System.IO.MemoryMappedFiles.MemoryMappedViewAccessor view;string name;int serial;
  public InventoryBox(){}
  static string Name(int pid,string generation){return @"Local\ClaudeNetworkGuard.Inventory."+pid+"."+Guid.ParseExact(generation,"N").ToString("N");}
  public static InventoryBox CreateHealth(int parent,string run){return CreateNamed(Name(parent,run)+".health");}
  public static InventoryBox OpenHealthWriter(int parent,string run){
   var box=new InventoryBox();box.name=Name(parent,run)+".health";
   box.map=System.IO.MemoryMappedFiles.MemoryMappedFile.OpenExisting(box.name,System.IO.MemoryMappedFiles.MemoryMappedFileRights.ReadWrite);
   box.view=box.map.CreateViewAccessor(0,Capacity,System.IO.MemoryMappedFiles.MemoryMappedFileAccess.ReadWrite);return box;
  }
  public static InventoryBox Create(int pid,string generation){return CreateNamed(Name(pid,generation));}
  static InventoryBox CreateNamed(string channel){
   var box=new InventoryBox();box.name=channel;box.map=System.IO.MemoryMappedFiles.MemoryMappedFile.CreateNew(box.name,Capacity);
   box.view=box.map.CreateViewAccessor();return box;
  }
  public void Publish(string json,int sequence){
   byte[] bytes=Encoding.UTF8.GetBytes(json);if(bytes.Length>Capacity-16)throw new InvalidDataException("Process inventory exceeds shared report capacity");
   view.Write(0,unchecked(++serial));Thread.MemoryBarrier();view.Write(4,sequence);view.Write(8,bytes.Length);view.WriteArray(16,bytes,0,bytes.Length);Thread.MemoryBarrier();view.Write(0,unchecked(++serial));
  }
  public string Read(int pid,string generation,int last){
   string wanted=Name(pid,generation);
   if(name!=wanted){Dispose();try{map=System.IO.MemoryMappedFiles.MemoryMappedFile.OpenExisting(wanted,System.IO.MemoryMappedFiles.MemoryMappedFileRights.Read);
    view=map.CreateViewAccessor(0,Capacity,System.IO.MemoryMappedFiles.MemoryMappedFileAccess.Read);name=wanted;
   }catch(FileNotFoundException){Dispose();return null;}}
   return ReadOwn(last);
  }
  public string ReadOwn(int last){
   int begin=view.ReadInt32(0);if(begin==0||(begin&1)!=0)return null;Thread.MemoryBarrier();
   int seq=view.ReadInt32(4),count=view.ReadInt32(8);if(seq<=last||count<=0||count>Capacity-16)return null;
   var bytes=new byte[count];view.ReadArray(16,bytes,0,count);Thread.MemoryBarrier();return view.ReadInt32(0)==begin?Encoding.UTF8.GetString(bytes):null;
  }
  public void Dispose(){if(view!=null)view.Dispose();if(map!=null)map.Dispose();view=null;map=null;name=null;}
 }
}

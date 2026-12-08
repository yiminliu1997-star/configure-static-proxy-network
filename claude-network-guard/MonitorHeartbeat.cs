using System;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Text;
using System.Threading;

namespace ClaudeGuard {
 public sealed class MonitorMark {
  public readonly DateTime At;
  public readonly string Step;
  public MonitorMark(DateTime at,string step){At=at;Step=step;}
 }

 // Only the monitor thread calls Advance. The background file is for diagnostics.
 // The sequence on either side of the payload prevents a torn cross-process read.
 public sealed class MonitorPulse : IDisposable {
  internal const int Capacity=1024, Header=20;
  internal static string Name(int pid,string token){return @"Local\ClaudeNetworkGuard.Progress."+pid+"."+token;}
  readonly int pid;
  readonly string role;
  readonly string path;
  readonly string statusPath;
  readonly MemoryMappedFile mapping;
  readonly MemoryMappedViewAccessor view;
  readonly Thread diagnostics;
  readonly ManualResetEvent stopping=new ManualResetEvent(false);
  readonly AutoResetEvent statusReady=new AutoResetEvent(false);
  volatile bool ending;
  string newestStatus,statusError;
  readonly byte[] buffer=new byte[Capacity-Header];
  MonitorMark latest;
  int sequence;
  string diagnosticError;
  public string Token {get;private set;}
  public string DiagnosticError {get{return Volatile.Read(ref diagnosticError);}}
  public string StatusError {get{return Volatile.Read(ref statusError);}}
  public MonitorPulse(string directory,int monitorPid):this(directory,monitorPid,"monitor",Guid.NewGuid().ToString("N")){}
  public MonitorPulse(string directory,int monitorPid,string component,string token){
   pid=monitorPid;
   role=component;
   path=Path.Combine(directory,component+"-progress.json");
   statusPath=Path.Combine(directory,component=="supervisor"?"supervisor.json":"status.json");
   Token=Guid.ParseExact(token,"N").ToString("N");
   mapping=MemoryMappedFile.CreateNew(Name(pid,Token),Capacity);
   view=mapping.CreateViewAccessor(0,Capacity,MemoryMappedFileAccess.ReadWrite);
   diagnostics=new Thread(WriteDiagnostics){IsBackground=true,Name="Claude monitor progress journal"};
   diagnostics.Start();
   if(component=="monitor"||component=="supervisor")new Thread(WriteStatus){IsBackground=true,Name="Guard status journal"}.Start();
  }
  public void Advance(string step){
   var mark=new MonitorMark(DateTime.UtcNow,step);
   int chars=step.Length;
   if(Encoding.UTF8.GetByteCount(step)>buffer.Length){
    chars=Math.Min(chars,buffer.Length/3);
    if(chars>0 && Char.IsHighSurrogate(step[chars-1]))chars--;
   }
   int count=Encoding.UTF8.GetBytes(step,0,chars,buffer,0);
   view.Write(0,unchecked(++sequence));
   Thread.MemoryBarrier();
   view.Write(8,mark.At.Ticks);view.Write(16,count);
   view.WriteArray(Header,buffer,0,count);
   Thread.MemoryBarrier();
   view.Write(0,unchecked(++sequence));
   Volatile.Write(ref latest,mark);
  }
  // A single writer per file preserves order. Under backpressure only the newest status is needed.
  public void PublishStatus(string json){
   Volatile.Write(ref newestStatus,json);statusReady.Set();
  }
  void WriteStatus(){
   string written=null;
   try{
    while(!ending){
     statusReady.WaitOne(1000);
     if(ending)return;
     string snapshot=Volatile.Read(ref newestStatus);
     if(snapshot==null || snapshot==written)continue;
     try{
      Data.WriteRaw(statusPath,snapshot);
      written=snapshot;Volatile.Write(ref statusError,null);
     }catch(IOException e){Volatile.Write(ref statusError,e.Message);}
      catch(UnauthorizedAccessException e){Volatile.Write(ref statusError,e.Message);}
    }
   }finally{statusReady.Dispose();}
  }
  void WriteDiagnostics(){
   MonitorMark written=null;
   try{
    while(!stopping.WaitOne(1500)){
     var mark=Volatile.Read(ref latest);
     if(mark==null || mark==written)continue;
     try{
      Data.Write(path,new{At=mark.At.ToString("o"),Pid=pid,ProgressToken=Token,RunId=Token,Role=role,Step=mark.Step});
      written=mark;Volatile.Write(ref diagnosticError,null);
     }catch(IOException e){Volatile.Write(ref diagnosticError,e.Message);}
      catch(UnauthorizedAccessException e){Volatile.Write(ref diagnosticError,e.Message);}
    }
   }finally{stopping.Dispose();}
  }
  public void Dispose(){
   if(ending)return;
   ending=true;
   if(role!="monitor"&&role!="supervisor")statusReady.Dispose();
   stopping.Set();
   view.Dispose();mapping.Dispose();
  }
 }

 // Diagnostic map opens can themselves be delayed by Windows. The coordinator only reads this cache.
 public sealed class ProbeProgress:IDisposable {
  sealed class Selection {internal int Pid;internal string Run;internal MonitorMark Mark;}
  Selection selected;volatile bool closed;
  public ProbeProgress(){new Thread(Follow){IsBackground=true,Name="Guard probe progress reader"}.Start();}
  public void Watch(int pid,string run){Volatile.Write(ref selected,new Selection{Pid=pid,Run=run});}
  public MonitorMark Read(int pid,string run){var s=Volatile.Read(ref selected);return s!=null&&s.Pid==pid&&s.Run==run?Volatile.Read(ref s.Mark):null;}
  public void Dispose(){closed=true;}
  void Follow(){
   using(var reader=new MonitorPulseReader()){
    while(!closed){var s=Volatile.Read(ref selected);
     if(s!=null)try{using(GuardTrace.Begin("Read full probe progress from shared memory","probe progress",s.Pid,"powershell")){
      var sample=reader.Read(s.Pid,s.Run);if(sample!=null)Volatile.Write(ref s.Mark,sample);
     }}catch(Exception e){GuardTrace.Event("probe-progress-warning",e.GetType().Name);}
     Thread.Sleep(250);
    }
   }
  }
 }
 public sealed class MonitorPulseReader : IDisposable {
  string name;
  public int OwnerPid {get;private set;}
  MemoryMappedFile mapping;
  MemoryMappedViewAccessor view;
  readonly byte[] buffer=new byte[MonitorPulse.Capacity-MonitorPulse.Header];
  public MonitorMark Read(int pid,string token){
   Guid id;
   if(pid<=0 || !Guid.TryParseExact(token,"N",out id)){Dispose();return null;}
   string requested=MonitorPulse.Name(pid,id.ToString("N"));
   if(requested!=name)Dispose();
   if(view==null){
    try{
     mapping=MemoryMappedFile.OpenExisting(requested,MemoryMappedFileRights.Read);
     view=mapping.CreateViewAccessor(0,MonitorPulse.Capacity,MemoryMappedFileAccess.Read);
     name=requested;OwnerPid=pid;
    }catch(FileNotFoundException){Dispose();return null;}
     catch(UnauthorizedAccessException){Dispose();return null;}
   }
   return ReadCurrent();
  }
  // A newer live publisher can replace its predecessor while that publisher's final heartbeat is still fresh.
  public MonitorMark TryHandoff(int pid,string token,DateTime after){
   Guid id;
   if(pid<=0||!Guid.TryParseExact(token,"N",out id)||name==MonitorPulse.Name(pid,id.ToString("N")))return null;
   using(var candidate=new MonitorPulseReader()){
    var mark=candidate.Read(pid,token);
    if(mark==null||mark.At<=after||mark.At<DateTime.UtcNow.AddSeconds(-10)||mark.At>DateTime.UtcNow.AddSeconds(5))return null;
    Dispose();OwnerPid=pid;name=candidate.name;mapping=candidate.mapping;view=candidate.view;
    candidate.mapping=null;candidate.view=null;return mark;
   }
  }
  public MonitorMark ReadCurrent(){
   if(view==null)return null;
   for(int attempt=0;attempt<3;attempt++){
    int before=view.ReadInt32(0);
    if(before==0 || (before&1)!=0)continue;
    Thread.MemoryBarrier();
    long ticks=view.ReadInt64(8);int count=view.ReadInt32(16);
    if(count<=0 || count>buffer.Length)continue;
    view.ReadArray(MonitorPulse.Header,buffer,0,count);
    Thread.MemoryBarrier();
    if(view.ReadInt32(0)==before && ticks>0 && ticks<=DateTime.MaxValue.Ticks)
     return new MonitorMark(new DateTime(ticks,DateTimeKind.Utc),Encoding.UTF8.GetString(buffer,0,count));
   }
   return null;
  }
  public void Dispose(){
   if(view!=null)view.Dispose();
   if(mapping!=null)mapping.Dispose();
   view=null;mapping=null;name=null;OwnerPid=0;
  }
 }
}

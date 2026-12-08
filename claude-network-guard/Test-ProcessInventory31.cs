// Compile together with ProcessInventory.cs. The only child is a private copy
// of this harness. Synthetic names, errors and recycled IDs never enter guard state.
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;
using ClaudeGuard;

internal static class Inventory31Tests {
 static void Check(bool ok,string description) {
  if(!ok) throw new InvalidOperationException(description);
 }
 static void Passed(string name) { Console.WriteLine("PASS "+name); }

 sealed class Fixture : IDisposable {
  internal readonly Process Child;
  internal readonly string Path;
  internal Fixture() {
   Path=Assembly.GetExecutingAssembly().Location;
   var info=new ProcessStartInfo(Path,"--standin");
   info.UseShellExecute=false; info.CreateNoWindow=true;
   info.RedirectStandardInput=true;info.RedirectStandardOutput=true;
   Child=Process.Start(info);
   if(Child.StandardOutput.ReadLine()!="ready")throw new InvalidOperationException("Stand-in startup");
  }
  internal void Exit() {
   if(Child.HasExited)return;
   Child.StandardInput.WriteLine("exit"); Child.StandardInput.Flush();
   if(!Child.WaitForExit(4000))throw new InvalidOperationException("Stand-in did not exit");
  }
  public void Dispose() {
   try { if(!Child.HasExited)Exit(); }
   finally { if(!Child.HasExited){Child.Kill();Child.WaitForExit(4000);} Child.Dispose(); }
  }
 }

 sealed class Scenario {
  internal readonly Fixture Fixture;
  internal int Reads,Waits,Lists;
  internal int InitialError=31,NextError=31,RecoverOn;
  internal string Candidate="claude",FirstStage="OpenProcess",LastStage="QueryFullProcessImageNameW";
  internal bool UseReplacement,ProtectedResult,Legacy,NoWaitHandle,KeepExitedEntry;
  private ProcessEntry lastEntry;
  internal Action<int> OnWait,DuringRead;
  internal Scenario(Fixture fixture){Fixture=fixture;}

  internal Dictionary<int,ProcessEntry> Roster() {
   Lists++;
   var real=Legacy ? ProcessTable.ReadClass(5) : ProcessTable.Read();
   var selected=new Dictionary<int,ProcessEntry>();
   ProcessEntry entry;
   if(real.TryGetValue(Fixture.Child.Id,out entry)){
    ulong key=UseReplacement ? entry.Instance+1 : entry.Instance;
    lastEntry=new ProcessEntry(entry.Id,Candidate,key,entry.UsesSequence);
    selected.Add(entry.Id,lastEntry);
   }
   if(KeepExitedEntry && selected.Count==0 && lastEntry!=null)selected.Add(lastEntry.Id,lastEntry);
   return selected;
  }
  internal string Read(int id,StringBuilder b,out int error,out string stage) {
   Check(id==Fixture.Child.Id,"attempted to inspect another process");
   Reads++;
   if(DuringRead!=null)DuringRead(Reads);
   if(Reads==RecoverOn) {
    string native=ProcessInventory.ReadProcessImage(id,b,out error,out stage);
    Check(String.Equals(native,Fixture.Path,StringComparison.OrdinalIgnoreCase),"could not read the real stand-in image");
    return ProtectedResult ? System.IO.Path.Combine(System.IO.Path.GetDirectoryName(Fixture.Path),"claude.exe") : native;
   }
   error=Reads==1?InitialError:NextError;
   stage=Reads==1?FirstStage:LastStage;
   return null;
  }
  internal ProcessSnapshot Run(){
   return ProcessInventory.Capture("",System.IO.Path.GetDirectoryName(Fixture.Path),null,Roster,Read,
    delegate(int ms) { Check(ms>0,"retry was not spaced");Waits++; if(OnWait!=null)OnWait(Waits); },
    delegate(int id){Check(id==Fixture.Child.Id,"wait handle requested for another process"); return NoWaitHandle ? null : ProcessInventory.OpenForExitCheck(id);});
  }
 }

 static void TestNativeIdentity(Fixture f) {
  var basic=ProcessTable.ReadClass(252);
  var full=ProcessTable.ReadClass(5);
  var fullEntry=full[f.Child.Id];
  Check(!fullEntry.UsesSequence && fullEntry.Instance==(ulong)f.Child.StartTime.ToUniversalTime().ToFileTimeUtc(),"legacy process creation identity incorrect");
  if(basic!=null) {
   var selected=basic[f.Child.Id];
   Check(selected.UsesSequence && selected.Instance!=0 && selected.IsPresent(ProcessTable.Read()),"unstable live sequence number");
   Check(String.Equals(selected.Name,System.IO.Path.GetFileNameWithoutExtension(f.Path),StringComparison.OrdinalIgnoreCase),"wrong native process name");
  }
  Passed("native process identity and creation-time fallback agree with the stand-in");
 }

 static void TestStable(Fixture f){
  var normal=new Scenario(f){RecoverOn=1};
  Check(normal.Run().Failures.Count==0 && normal.Waits==0 && normal.Lists==1,"ordinary read changed");
  Passed("normal path does not wait or rescan");
  foreach(int recovery in new[]{2,3}){
   var recovered=new Scenario(f){RecoverOn=recovery,ProtectedResult=true};
   var s=recovered.Run();
   Check(s.Failures.Count==0 && s.Unreadable==0 && s.Matches.Count==1 && s.Matches[0].Id==f.Child.Id && recovered.Waits==recovery-1,"recovered path was not processed");
  }
  Passed("a recovered path is checked normally on either retry");
  foreach(string first in new[]{"OpenProcess","QueryFullProcessImageNameW"}){
   var live=new Scenario(f){FirstStage=first};
   var s=live.Run();
   Check(!f.Child.HasExited && s.Failures.Count==1 && s.Failures[0].Contains("31 at "+first) && s.Failures[0].Contains("after 2 retries") && live.Reads==3 && live.Waits==2,"persistent live unreadability was not reported correctly");
  }
  Passed("a surviving unreadable process reports a lock condition only after both retries");
  foreach(int later in new[]{5,6,87}){
   var changed=new Scenario(f){NextError=later};
   Check(changed.Run().Failures.Count==1 && !f.Child.HasExited,"a later error hid a still-alive process");
  }
  var deniedWait=new Scenario(f){NoWaitHandle=true};
  Check(deniedWait.Run().Failures.Count==1 && deniedWait.Reads==3,"missing wait permission suppressed a live failure");
  var legacy=new Scenario(f){Legacy=true};
  Check(legacy.Run().Failures.Count==1 && legacy.Reads==3,"legacy live confirmation");
  foreach(int original in new[]{5,6,87}){
   var other=new Scenario(f){InitialError=original};
   Check(other.Run().Failures.Count==(original==5?1:0) && other.Waits==0,"unrelated error policy changed");
  }
  var unrelated=new Scenario(f){Candidate="unrelated-fixture"};
  Check(unrelated.Run().Failures.Count==0 && unrelated.Waits==0,"unrelated process was reclassified");
  Passed("other error policies and unrelated process names retain their previous behavior");
 }

 static void TestRecycled(Fixture f){
  var replaced=new Scenario(f);
  replaced.OnWait=delegate(int count){replaced.UseReplacement=true;};
  var s=replaced.Run();
  Check(s.Failures.Count==0 && s.Matches.Count==0 && replaced.Reads==1,"recycled PID treated as original");
  var during=new Scenario(f){RecoverOn=2,ProtectedResult=true};
  during.DuringRead=delegate(int count){if(count==2)during.UseReplacement=true;};
  s=during.Run();
  Check(s.Failures.Count==0 && s.Matches.Count==0,"replacement image accepted as the original");
  var legacy=new Scenario(f){Legacy=true};
  legacy.OnWait=delegate(int count){legacy.UseReplacement=true;};
  Check(legacy.Run().Failures.Count==0 && legacy.Reads==1,"fallback PID reuse");
  Passed("same-name PID reuse before or during a retry discards the original");
 }

 static void TestExit(bool onFinalRead,bool legacy) {
  using(var f=new Fixture()) {
   var e=new Scenario(f){Legacy=legacy,KeepExitedEntry=true};
   if(onFinalRead)e.DuringRead=delegate(int n){if(n==3)f.Exit();};
   else e.OnWait=delegate(int n){if(n==1)f.Exit();};
   var s=e.Run();
   Check(f.Child.HasExited && s.Failures.Count==0 && s.Matches.Count==0 && e.Reads==(onFinalRead?3:1),"confirmed exit was not skipped: reads="+e.Reads+", waits="+e.Waits+", failures="+s.Failures.Count);
  }
  Passed((legacy?"legacy":"native")+" real stand-in exit "+(onFinalRead?"during final read":"before first retry")+" produces no lock condition");
 }

 static void TestBatch() {
  int waits=0, reads=0, lists=0;
  var roster=new Dictionary<int,ProcessEntry>();
  for(int i=1;i<=128;i++)roster.Add(i,new ProcessEntry(i,"claude",(ulong)i,true));
  ProcessInventory.ReadImage read=delegate(int id,StringBuilder buf,out int error,out string stage){reads++;error=31;stage="OpenProcess";return null;};
  var s=ProcessInventory.Capture("","",null,delegate{lists++;return roster;},read,delegate(int ms){waits++;},delegate(int id){return null;});
  Check(s.Failures.Count==128 && reads==384 && waits==2 && lists==5,"retry delays or lookups multiplied across candidates");
  bool threw=false; int calls=0;
  try{ProcessInventory.Capture("","",null,delegate{if(++calls>1)throw new InvalidDataException("simulated inventory failure");return roster;},read,delegate(int ms){},delegate(int id){return null;});}
  catch(InvalidDataException){threw=true;}
  Check(threw,"an unavailable process table was treated as proof of exit");
  Passed("bursts share bounded retry delays; a failed roster read cannot certify an exit");
 }

 static int Main(string[] args) {
  if(args.Length==1 && args[0]=="--standin"){Console.WriteLine("ready");Console.ReadLine();return 0;}
  try{
   using(var f=new Fixture()){TestNativeIdentity(f);TestStable(f);TestRecycled(f);}
   TestExit(false,false);TestExit(true,false);TestExit(false,true);TestExit(true,true);TestBatch();
   return 0;
  }catch(Exception e){Console.Error.WriteLine("FAIL "+e.GetType().Name+" "+e.Message);return 1;}
 }
}

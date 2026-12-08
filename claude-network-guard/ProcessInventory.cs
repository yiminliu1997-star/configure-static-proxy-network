using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;

namespace ClaudeGuard {
 public sealed class ImageMatch {
  public int Id {get;set;}
  public string Name {get;set;}
  public string Path {get;set;}
 }

 public sealed class ScanStep {
  public readonly string Name;
  public readonly int Id;
  readonly Stopwatch age=Stopwatch.StartNew();
  public ScanStep(string name,int id){Name=name;Id=id;}
  public long Milliseconds {get{return age.ElapsedMilliseconds;}}
  public override string ToString(){return Id<0?Name:Name+" PID "+Id;}
 }

 public sealed class ProcessSnapshot {
  public string InventoryModuleId {get{return typeof(ProcessInventory).Module.ModuleVersionId.ToString("N");}}
  public List<ImageMatch> Matches {get;private set;}
  public List<string> Failures {get;private set;}
  public int Examined {get;set;}
  public int Unreadable {get;set;}
  public long ElapsedMs {get;set;}
  public long EnumerateMs {get;set;}
  public long SlowestMs {get;set;}
  public string Slowest {get;set;}
  public ProcessSnapshot(){Matches=new List<ImageMatch>();Failures=new List<string>();}
 }

 // The sequence number belongs to the kernel process object, even when opening
 // that process by PID is already failing. Windows versions without the basic
 // information class return the creation FILETIME in the full process table.
 internal sealed class ProcessEntry {
  internal readonly int Id;
  internal readonly string Name;
  internal readonly ulong Instance;
  internal readonly bool UsesSequence;

  internal ProcessEntry(int id, string name, ulong instance, bool usesSequence) {
   Id = id;
   Name = name;
   Instance = instance;
   UsesSequence = usesSequence;
  }

  internal bool IsPresent(Dictionary<int, ProcessEntry> table) {
   ProcessEntry current;
   if (!table.TryGetValue(Id, out current)) return false;
   if (UsesSequence != current.UsesSequence)
    throw new InvalidOperationException("Process identity source changed during confirmation");
   return current.Instance == Instance;
  }
 }

 internal static class ProcessTable {
  private const int FullInformation = 5, BasicInformation = 252;
  private const int LengthMismatch = unchecked((int)0xc0000004);
  private const int BufferTooSmall = unchecked((int)0xc0000023);
  private const int UnsupportedClass = unchecked((int)0xc0000003);
  private const int NotImplemented = unchecked((int)0xc0000002);
  private const int NotSupported = unchecked((int)0xc00000bb);

  [StructLayout(LayoutKind.Sequential)]
  private struct UnicodeText {
   internal ushort Length, MaximumLength;
   internal IntPtr Buffer;
  }
  [StructLayout(LayoutKind.Sequential)]
  private struct BasicHeader {
   internal uint Next;
   internal IntPtr Pid, ParentPid;
   internal ulong Sequence;
   internal UnicodeText ImageName;
  }
  // Prefix through UniqueProcessId of SYSTEM_PROCESS_INFORMATION on NT6+.
  [StructLayout(LayoutKind.Sequential)]
  private struct FullHeader {
   internal uint Next, ThreadCount;
   internal long WorkingSetPrivate;
   internal uint HardFaults, ThreadHighWater;
   internal ulong Cycles, Created, UserTime, KernelTime;
   internal UnicodeText ImageName;
   internal int BasePriority;
   internal IntPtr Pid;
  }

  [DllImport("ntdll.dll")]
  private static extern int NtQuerySystemInformation(int informationClass, IntPtr buffer, int capacity, out int used);

  internal static Dictionary<int, ProcessEntry> Read() {
   return ReadClass(BasicInformation) ?? ReadClass(FullInformation);
  }

  internal static Dictionary<int, ProcessEntry> ReadClass(int informationClass) {
   bool basic = informationClass == BasicInformation;
   int prefix = Marshal.SizeOf(basic ? typeof(BasicHeader) : typeof(FullHeader));
   int capacity = basic ? 65536 : 262144;
   while (true) {
    IntPtr memory = Marshal.AllocHGlobal(capacity);
    try {
     int used;
     int status = NtQuerySystemInformation(informationClass, memory, capacity, out used);
     if (status == LengthMismatch || status == BufferTooSmall) {
      capacity = Math.Max(checked(capacity * 2), used);
      continue;
     }
     if (basic && (status == UnsupportedClass || status == NotImplemented || status == NotSupported)) return null;
     if (status != 0) throw new InvalidOperationException("Process inventory query failed: NTSTATUS " + status.ToString("X8"));
     if (used < prefix || used > capacity) throw new InvalidDataException("Invalid process inventory size");

     var table = new Dictionary<int, ProcessEntry>();
     int offset = 0;
     while (true) {
      if (offset > used - prefix) throw new InvalidDataException("Truncated process inventory entry");
      IntPtr item = IntPtr.Add(memory, offset);
      uint next;
      IntPtr pid;
      ulong instance;
      UnicodeText text;
      if (basic) {
       var row = (BasicHeader)Marshal.PtrToStructure(item, typeof(BasicHeader));
       next = row.Next; pid = row.Pid; instance = row.Sequence; text = row.ImageName;
      } else {
       var row = (FullHeader)Marshal.PtrToStructure(item, typeof(FullHeader));
       next = row.Next; pid = row.Pid; instance = row.Created; text = row.ImageName;
      }
      int id = unchecked((int)pid.ToInt64());
      string name = id == 0 ? "Idle" : "";
      if (text.Length != 0) {
       long start = text.Buffer.ToInt64() - memory.ToInt64();
       if ((text.Length & 1) != 0 || text.Length > text.MaximumLength || start < 0 || start > used - text.Length)
        throw new InvalidDataException("Invalid process inventory name");
       name = Marshal.PtrToStringUni(text.Buffer, text.Length / 2);
       if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)) name = name.Substring(0, name.Length - 4);
      }
      table.Add(id, new ProcessEntry(id, name, instance, basic));
      if (next == 0) return table;
      if (next < prefix || next > used - offset) throw new InvalidDataException("Invalid process inventory offset");
      offset = checked(offset + (int)next);
     }
    } finally { Marshal.FreeHGlobal(memory); }
   }
  }
 }

 public static class ProcessInventory {
  const uint QueryLimitedInformation=0x1000, Terminate=0x0001;
  const int InsufficientBuffer=122, InvalidParameter=87, InvalidHandle=6;
  static readonly Regex package=new Regex(@"^C:\\Program Files\\WindowsApps\\Claude_[^\\]+\\app\\(?:[^\\]+\\)*[^\\]+\.exe$",RegexOptions.IgnoreCase|RegexOptions.CultureInvariant);

  [DllImport("kernel32.dll",SetLastError=true)]
  static extern SafeProcessHandle OpenProcess(uint access,bool inherit,int pid);
  [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true,ExactSpelling=true)]
  static extern bool QueryFullProcessImageNameW(SafeProcessHandle process,uint flags,StringBuilder buffer,ref int size);
  [DllImport("kernel32.dll",SetLastError=true)]
  static extern bool TerminateProcess(SafeProcessHandle process,uint exitCode);

  static string ImagePath(SafeProcessHandle process,StringBuilder buffer,out int error){
   for(;;){
    int size=buffer.Capacity;
    if(QueryFullProcessImageNameW(process,0,buffer,ref size)){
     error=0;
     string path=buffer.ToString(0,size);
     if(path.StartsWith(@"\\?\UNC\",StringComparison.OrdinalIgnoreCase))return @"\\"+path.Substring(8);
     return path.StartsWith(@"\\?\",StringComparison.Ordinal)?path.Substring(4):path;
    }
    error=Marshal.GetLastWin32Error();
    if(error!=InsufficientBuffer||buffer.Capacity>=32768)return null;
    buffer.EnsureCapacity(Math.Min(32768,buffer.Capacity*2));
   }
  }

  public static bool IsProtected(string name,string path,string dedicatedNode,string codeRoot){
   if(String.IsNullOrEmpty(path))return false;
   if(package.IsMatch(path))return true; // Also covers future helpers with previously unknown names.
   if(String.Equals(name,"node",StringComparison.OrdinalIgnoreCase)||String.Equals(name,"node.exe",StringComparison.OrdinalIgnoreCase))
    return String.Equals(path,dedicatedNode,StringComparison.OrdinalIgnoreCase);
   return (String.Equals(name,"claude",StringComparison.OrdinalIgnoreCase)||String.Equals(name,"claude.exe",StringComparison.OrdinalIgnoreCase))
    &&!String.IsNullOrEmpty(codeRoot)&&path.StartsWith(codeRoot.TrimEnd('\\')+"\\",StringComparison.OrdinalIgnoreCase);
  }

  static bool KnownCandidate(string name){
   return String.Equals(name,"claude",StringComparison.OrdinalIgnoreCase)||String.Equals(name,"cowork-svc",StringComparison.OrdinalIgnoreCase)
    ||name.StartsWith("claude-ssh-",StringComparison.OrdinalIgnoreCase)||String.Equals(name,"github-mcp-server",StringComparison.OrdinalIgnoreCase)
    ||String.Equals(name,"chrome-native-host",StringComparison.OrdinalIgnoreCase);
  }

  private const int GeneralFailure = 31;
  private const int ConfirmationAttempts = 2;
  private const int ConfirmationDelayMs = 100;

  internal delegate string ReadImage(int id, StringBuilder buffer, out int error, out string stage);
  private sealed class PendingRead {
   internal readonly ProcessEntry Process;
   internal readonly string FirstStage;
   private SafeProcessHandle exitHandle;
   internal void Pin(Func<int, SafeProcessHandle> openWait) {
    if (exitHandle == null) exitHandle = openWait(Process.Id);
   }
   internal bool StillPresent(Dictionary<int, ProcessEntry> table, Func<int, SafeProcessHandle> openWait) {
    if (!Process.IsPresent(table)) return false;
    Pin(openWait);
    // A terminating kernel object can linger in the process table after its
    // handle has been signaled. An unavailable wait handle proves no exit.
    return exitHandle == null || WaitForSingleObject(exitHandle, 0) != 0;
   }
   internal void Close() { if (exitHandle != null) exitHandle.Dispose(); }
   internal string Path, LastStage;
   internal int LastError;
   internal PendingRead(ProcessEntry process, string firstStage) { Process = process; FirstStage = firstStage; }
  }

  internal static string ReadProcessImage(int id, StringBuilder buffer, out int error, out string stage) {
   using (var handle = OpenProcess(QueryLimitedInformation, false, id)) {
    if (handle.IsInvalid) {
     error = Marshal.GetLastWin32Error();
     stage = "OpenProcess";
     return null;
    }
    stage = "QueryFullProcessImageNameW";
    return ImagePath(handle, buffer, out error);
   }
  }

  private static void AddMatch(ProcessSnapshot snapshot, int id, string path, string dedicatedNode, string codeRoot) {
   string name = Path.GetFileNameWithoutExtension(path);
   if (IsProtected(name, path, dedicatedNode, codeRoot))
    snapshot.Matches.Add(new ImageMatch { Id=id, Name=name, Path=path });
  }

  private static string Inspect(ProcessEntry process, ProcessSnapshot snapshot, StringBuilder buffer,
                               ReadImage read, Action<ScanStep> progress, out int error, out string stage) {
   var step = new ScanStep(process.Name, process.Id);
   if (progress != null) progress(step);
   string path = read(process.Id, buffer, out error, out stage);
   long elapsed = step.Milliseconds;
   if (snapshot.Slowest == null || elapsed > snapshot.SlowestMs) {
    snapshot.Slowest = step.ToString();
    snapshot.SlowestMs = elapsed;
   }
   return path;
  }

  public static ProcessSnapshot Capture(string dedicatedNode, string codeRoot, Action<ScanStep> progress) {
   return Capture(dedicatedNode, codeRoot, progress, ProcessTable.Read, ReadProcessImage, System.Threading.Thread.Sleep, OpenForExitCheck);
  }

  internal static ProcessSnapshot Capture(string dedicatedNode, string codeRoot, Action<ScanStep> progress,
                                          Func<Dictionary<int, ProcessEntry>> list, ReadImage read, Action<int> wait, Func<int, SafeProcessHandle> openWait) {
   var snapshot = new ProcessSnapshot();
   var buffer = new StringBuilder(512);
   var pending = new List<PendingRead>();
   var total = Stopwatch.StartNew();
   if (progress != null) progress(new ScanStep("列出系统进程", -1));
   var initial = list();
   snapshot.EnumerateMs = total.ElapsedMilliseconds;
   foreach (var process in initial.Values) {
    snapshot.Examined++;
    int error;
    string stage;
    string path = Inspect(process, snapshot, buffer, read, progress, out error, out stage);
    if (path != null) {
     AddMatch(snapshot, process.Id, path, dedicatedNode, codeRoot);
    } else {
     snapshot.Unreadable++;
     if (!KnownCandidate(process.Name)) continue;
     if (error == GeneralFailure) pending.Add(new PendingRead(process, stage));
     else if (error != InvalidParameter && error != InvalidHandle)
      snapshot.Failures.Add("Cannot inspect " + process.Name + " PID " + process.Id + " (Win32 " + error + ")");
    }
   }

   if (pending.Count != 0) ConfirmGeneralFailures(pending, dedicatedNode, codeRoot, snapshot, buffer, progress, list, read, wait, openWait);
   snapshot.ElapsedMs = total.ElapsedMilliseconds;
   return snapshot;
  }

  private static void ConfirmGeneralFailures(List<PendingRead> candidates, string dedicatedNode, string codeRoot,
                                            ProcessSnapshot snapshot, StringBuilder buffer, Action<ScanStep> progress,
                                            Func<Dictionary<int, ProcessEntry>> list, ReadImage read, Action<int> wait,
                                            Func<int, SafeProcessHandle> openWait) {
   // Pin any obtainable original process object. When SYNCHRONIZE is denied,
   // the independent kernel roster still distinguishes a reused PID.
   var pending = new List<PendingRead>(candidates);
   try {
    foreach (var p in pending) p.Pin(openWait);
    // Share both waits across candidates so a burst of exits cannot stall the scanner.
    for (int attempt=1; attempt<=ConfirmationAttempts && pending.Count!=0; attempt++) {
     wait(ConfirmationDelayMs);
     var before = list();
     pending.RemoveAll(p => !p.StillPresent(before, openWait));
     if (pending.Count == 0) break;
     foreach (var p in pending)
      p.Path = Inspect(p.Process, snapshot, buffer, read, progress, out p.LastError, out p.LastStage);

     // Recheck identity even after a successful read: it might have read the replacement.
     var after = list();
     for (int i=pending.Count-1; i>=0; i--) {
      PendingRead p = pending[i];
      if (p.StillPresent(after, openWait)) {
       if (p.Path != null) {
        snapshot.Unreadable--;
        AddMatch(snapshot, p.Process.Id, p.Path, dedicatedNode, codeRoot);
       } else if (attempt < ConfirmationAttempts) {
        continue;
       } else {
        snapshot.Failures.Add("Cannot inspect " + p.Process.Name + " PID " + p.Process.Id
         + " (Win32 31 at " + p.FirstStage + "; same process still present after " + attempt
         + " retries; last " + p.LastStage + ": Win32 " + p.LastError + ")");
       }
      }
      pending.RemoveAt(i);
     }
    }
   } finally { foreach (var p in candidates) p.Close(); }
  }

  [DllImport("kernel32.dll", SetLastError=true)]
  private static extern uint WaitForSingleObject(SafeProcessHandle handle, uint milliseconds);

  internal static SafeProcessHandle OpenForExitCheck(int id) {
   const uint Synchronize = 0x00100000;
   var handle = OpenProcess(Synchronize, false, id);
   if (!handle.IsInvalid) return handle;
   handle.Dispose();
   return null;
  }

  public static bool StopExact(int id,string expectedPath){
   using(var handle=OpenProcess(QueryLimitedInformation|Terminate,false,id)){
    int error;
    if(handle.IsInvalid){
     error=Marshal.GetLastWin32Error();
     if(error==InvalidParameter||error==InvalidHandle)return false;
     throw new Win32Exception(error);
    }
    string path=ImagePath(handle,new StringBuilder(512),out error);
    if(path==null)throw new Win32Exception(error);
    if(!String.Equals(path,expectedPath,StringComparison.OrdinalIgnoreCase))return false;
    // Validation and termination operate on the same kernel object, never on a reopened PID.
    if(!TerminateProcess(handle,unchecked((uint)-1)))throw new Win32Exception(Marshal.GetLastWin32Error());
    return true;
   }
  }
 }
}

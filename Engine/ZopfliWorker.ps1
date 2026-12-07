param([Parameter(Mandatory)][string]$Folder,[ValidateRange(0,1000)][int]$Iterations=5,[ValidateRange(0,32)][int]$MaxThreads=0)
$ErrorActionPreference='Stop'
$dll=Join-Path $PSScriptRoot 'zopfli.dll'
$meta=Get-Content -Raw (Join-Path $PSScriptRoot 'zopfli-source.json')|ConvertFrom-Json
if((Get-FileHash -LiteralPath $dll).Hash -ne $meta.SHA256){throw 'Zopfli library checksum mismatch'}
$fastDll=Join-Path $PSScriptRoot 'libdeflate.dll'
$fastMeta=Get-Content -LiteralPath (Join-Path $PSScriptRoot 'libdeflate-source.json') -Raw|ConvertFrom-Json
if((Get-FileHash -LiteralPath $fastDll).Hash -ne $fastMeta.SHA256){throw 'Libdeflate library checksum mismatch'}
if(-not [Environment]::Is64BitProcess){throw 'Требуется PowerShell 7 x64.'}
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
public static class MiamiRoZopfli {
 [StructLayout(LayoutKind.Sequential)] public struct Options { public int verbose, verbose_more, numiterations, blocksplitting, blocksplittinglast, blocksplittingmax; }
 [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void Init(ref Options opts);
 [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void Compress(ref Options opts, int format, [In] byte[] data, UIntPtr size, ref IntPtr result, ref UIntPtr length);
 [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate IntPtr Allocate(int level);
 [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate void Release(IntPtr compressor);
 [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate UIntPtr Bound(IntPtr compressor,UIntPtr size);
 [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate UIntPtr FastCompress(IntPtr compressor,[In] byte[] input,UIntPtr inputSize,[Out] byte[] output,UIntPtr outputSize);
 public static void Run(string dll,string fastDll, string folder, int iterations, int maxThreads) {
  IntPtr library=NativeLibrary.Load(dll);
  var init=Marshal.GetDelegateForFunctionPointer<Init>(NativeLibrary.GetExport(library,"ZopfliInitOptions"));
  var compress=Marshal.GetDelegateForFunctionPointer<Compress>(NativeLibrary.GetExport(library,"ZopfliCompress"));
  IntPtr fastLibrary=NativeLibrary.Load(fastDll);
  var allocate=Marshal.GetDelegateForFunctionPointer<Allocate>(NativeLibrary.GetExport(fastLibrary,"libdeflate_alloc_compressor"));
  var release=Marshal.GetDelegateForFunctionPointer<Release>(NativeLibrary.GetExport(fastLibrary,"libdeflate_free_compressor"));
  var bound=Marshal.GetDelegateForFunctionPointer<Bound>(NativeLibrary.GetExport(fastLibrary,"libdeflate_deflate_compress_bound"));
  var fastCompress=Marshal.GetDelegateForFunctionPointer<FastCompress>(NativeLibrary.GetExport(fastLibrary,"libdeflate_deflate_compress"));
  int done=0;
  string[] files=Directory.GetFiles(folder,"*.decoded");
  long memory=GC.GetGCMemoryInfo().TotalAvailableMemoryBytes;
  // Reserve memory for the main archive process and the operating system.
  long budget=Math.Max(0,memory-3L*1024*1024*1024);
  int memoryThreads=(int)Math.Max(1,Math.Min(2,budget/(1024L*1024*1024)));
  int threads=Math.Min(memoryThreads,Environment.ProcessorCount);
  if(maxThreads>0)threads=Math.Min(threads,maxThreads);
  // Native Zopfli keeps output allocations until this worker exits.
  if(iterations>0)threads=1;
  Array.Sort(files,StringComparer.Ordinal);
  Console.WriteLine("Lossless compression: "+files.Length+" resources, "+threads+" workers");
  using var heartbeat=new Timer(_=>Console.WriteLine("Lossless compression: working, "+Volatile.Read(ref done)+"/"+files.Length),null,10000,10000);
  Parallel.ForEach(files,new ParallelOptions {MaxDegreeOfParallelism=threads},file=>{
   long inputLength=new FileInfo(file).Length;
   if(inputLength>=8*1024*1024)Console.WriteLine("Lossless compression: large resource "+(inputLength/1024/1024)+" MiB (working)");
   if(iterations==0){
    // Keep very large resources streaming; normal resources use native level 12
    // before the orders-of-magnitude slower Zopfli fallback is considered.
    if(inputLength>128L*1024*1024){
     using var source=new FileStream(file,FileMode.Open,FileAccess.Read,FileShare.Read,131072,FileOptions.SequentialScan);
     using var target=new FileStream(Path.ChangeExtension(file,"packed"),FileMode.Create,FileAccess.Write,FileShare.None,131072,FileOptions.SequentialScan);
     using var deflate=new DeflateStream(target,CompressionLevel.SmallestSize,true);source.CopyTo(deflate,131072);
    }else{
     byte[] input=File.ReadAllBytes(file);IntPtr compressor=allocate(12);
     if(compressor==IntPtr.Zero)throw new OutOfMemoryException("Cannot allocate libdeflate compressor");
     try{
      ulong maximum=bound(compressor,(UIntPtr)input.Length).ToUInt64();
      if(maximum>int.MaxValue)throw new IOException("Compression buffer too large");
      byte[] output=new byte[(int)maximum];ulong size=fastCompress(compressor,input,(UIntPtr)input.Length,output,(UIntPtr)output.Length).ToUInt64();
      if(size==0 || size>(ulong)output.Length)throw new IOException("Native deflate failed");
      using var target=new FileStream(Path.ChangeExtension(file,"packed"),FileMode.Create,FileAccess.Write,FileShare.None,131072,FileOptions.SequentialScan);target.Write(output,0,(int)size);
     }finally{release(compressor);}
    }
   }else{
    byte[] input=File.ReadAllBytes(file);
    Options opts=new Options();init(ref opts);opts.numiterations=iterations;
    IntPtr result=IntPtr.Zero;UIntPtr length=UIntPtr.Zero;
    compress(ref opts,2,input,(UIntPtr)input.Length,ref result,ref length);
    ulong n=length.ToUInt64();if(result==IntPtr.Zero || n>int.MaxValue)throw new Exception("Native compression failed");
    byte[] output=new byte[(int)n];Marshal.Copy(result,output,0,output.Length);
    File.WriteAllBytes(Path.ChangeExtension(file,"packed"),output);
   }
   // This DLL uses a private static CRT with no exported free. Output allocations
   // live only in this isolated one-shot worker; Windows releases them on exit.
   int count=Interlocked.Increment(ref done);if(count%50==0 || inputLength>=8*1024*1024)Console.WriteLine("Lossless compression: "+count+"/"+files.Length);
  });
  Console.WriteLine("Lossless compression complete: "+files.Length);
 }
}
'@
[MiamiRoZopfli]::Run($dll,$fastDll,$Folder,$Iterations,$MaxThreads)

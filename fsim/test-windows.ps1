# Verify a packaged fsim toolchain on Windows: the compiler, linker and
# debugger work, the LLVM overlay builds against the shipped libLLVM with
# RTTI, the static LLVM package links fsim's components without libLLVM, and
# the redistributable omits the GPL/LGPL build tools.
param(
  [Parameter(Mandatory = $true)][string]$Dist,
  [Parameter(Mandatory = $true)][string]$Name
)
$ErrorActionPreference = 'Stop'

function Check([bool]$Condition, [string]$Message) {
  if (-not $Condition) { throw "toolchain test failed: $Message" }
}

function Run([string]$Program, [string[]]$Arguments) {
  # Windows PowerShell turns redirected stderr into errors; judge native
  # commands by their exit status alone.
  $previous = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $output = & $Program @Arguments 2>&1 | Out-String
  } finally {
    $ErrorActionPreference = $previous
  }
  if ($LASTEXITCODE -ne 0) {
    throw "$Program $($Arguments -join ' ') failed ($LASTEXITCODE):`n$output"
  }
  return $output
}

$dist = (Resolve-Path $Dist).Path
$work = Join-Path ([IO.Path]::GetTempPath()) "fsim-toolchain-test"
if (Test-Path $work) { Remove-Item -Recurse -Force $work }
New-Item -ItemType Directory -Path $work | Out-Null

# The build toolchain with the LLVM overlay extracted over it, as fsim CI uses it.
$build = Join-Path $work "build"
Expand-Archive (Join-Path $dist "$Name.zip") $build
Expand-Archive (Join-Path $dist "$Name-llvm-dev.zip") $build -Force
Expand-Archive (Join-Path $dist "$Name-llvm-static.zip") $build -Force
$root = Join-Path $build $Name
$bin = Join-Path $root "bin"
$env:PATH = "$bin;$env:PATH"

foreach ($arch in 'i686', 'armv7', 'aarch64', 'arm64ec') {
  Check (-not (Test-Path (Join-Path $root "$arch-w64-mingw32"))) "$arch sysroot is present"
}
Check (-not (Get-ChildItem (Join-Path $root "lib/clang/*/lib/linux") -ErrorAction SilentlyContinue)) `
  "native Linux runtimes are present"
$exports = Run "$bin/llvm-readobj.exe" @('--coff-exports', "$bin/libLLVM-22.dll")
Check ($exports -match '_ZTIN4llvm') "libLLVM-22.dll exports no RTTI type information"
$triple = (Run "$bin/clang++.exe" @('-print-target-triple')).Trim()
Check ($triple -eq 'x86_64-w64-windows-gnu') "unexpected default target $triple"

# Compile, link and run C++20 against the shared libc++.
$src = Join-Path $work "src"
New-Item -ItemType Directory -Path $src | Out-Null
Set-Content -Path "$src/hello.cpp" -Encoding ascii -Value @'
#include <format>
#include <iostream>
extern "C" __declspec(dllimport) int plugin_answer();
int main() {
    std::cout << std::format("answer={}", plugin_answer()) << '\n';
    return plugin_answer() == 42 ? 0 : 1;
}
'@
Set-Content -Path "$src/plugin.cpp" -Encoding ascii -Value @'
#include <string>
extern "C" __declspec(dllexport) int plugin_answer() {
    return static_cast<int>(std::string(42, 'x').size());
}
'@
Run "$bin/clang++.exe" @('-std=c++20', '-g', '-shared', "$src/plugin.cpp",
  '-o', "$src/plugin.dll", "-Wl,--out-implib,$src/libplugin.dll.a") | Out-Null
Run "$bin/clang++.exe" @('-std=c++20', '-g', "$src/hello.cpp",
  "-L$src", '-lplugin', '-o', "$src/hello.exe") | Out-Null
$env:PATH = "$src;$env:PATH"
$hello = Run "$src/hello.exe" @()
Check ($hello -match 'answer=42') "hello.exe printed: $hello"

# Debug the program: stop at the plug-in function and show the frame.
$lldb = Run "$bin/lldb.exe" @('--batch', '-o', 'breakpoint set --name plugin_answer',
  '-o', 'run', '-o', 'bt', '-o', 'continue', "$src/hello.exe")
Check ($lldb -match 'stop reason = breakpoint') "lldb did not stop at the breakpoint:`n$lldb"
Check ($lldb -match 'plugin_answer') "lldb backtrace lacks plugin_answer:`n$lldb"
Run "$bin/lldb-dap.exe" @('--help') | Out-Null

# Build against the LLVM CMake package; dynamic_cast needs libLLVM RTTI.
$cmakeSource = Join-Path $work "llvm-consumer"
New-Item -ItemType Directory -Path $cmakeSource | Out-Null
Set-Content -Path "$cmakeSource/CMakeLists.txt" -Encoding ascii -Value @'
cmake_minimum_required(VERSION 3.20)
project(llvm_consumer CXX)
find_package(LLVM 22.1.8 EXACT CONFIG REQUIRED)
add_executable(llvm_consumer main.cpp)
target_include_directories(llvm_consumer SYSTEM PRIVATE ${LLVM_INCLUDE_DIRS})
target_compile_features(llvm_consumer PRIVATE cxx_std_17)
target_link_libraries(llvm_consumer PRIVATE LLVM)
'@
Set-Content -Path "$cmakeSource/main.cpp" -Encoding ascii -Value @'
#include <llvm/Config/llvm-config.h>
#include <llvm/IR/Constants.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Type.h>
#include <llvm/Support/raw_ostream.h>
int main() {
    llvm::LLVMContext context;
    auto* constant = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context), 7);
    // raw_ostream is polymorphic, so this cast needs libLLVM's RTTI.
    llvm::raw_ostream* stream = &llvm::outs();
    auto* file = dynamic_cast<llvm::raw_fd_ostream*>(stream);
    llvm::outs() << "llvm=" << LLVM_VERSION_STRING
                 << " value=" << constant->getZExtValue()
                 << " rtti=" << (file != nullptr) << "\n";
    return constant->getZExtValue() == 7 && file != nullptr ? 0 : 1;
}
'@
$cmakeBuild = Join-Path $work "llvm-consumer-build"
Run "cmake" @('-S', $cmakeSource, '-B', $cmakeBuild, '-G', 'Ninja',
  "-DCMAKE_CXX_COMPILER=$bin/clang++.exe",
  "-DLLVM_DIR=$root/lib/cmake/llvm") | Out-Null
Run "cmake" @('--build', $cmakeBuild) | Out-Null
$consumer = Run "$cmakeBuild/llvm_consumer.exe" @()
Check ($consumer -match 'llvm=22\.1\.8 value=7 rtti=1') "LLVM consumer printed: $consumer"

# Link the components fsim's code generator uses from the static package:
# no libLLVM import, RTTI, and an ORC JIT.
$staticSource = Join-Path $work "llvm-static-consumer"
New-Item -ItemType Directory -Path $staticSource | Out-Null
Set-Content -Path "$staticSource/CMakeLists.txt" -Encoding ascii -Value @'
cmake_minimum_required(VERSION 3.20)
project(llvm_static_consumer CXX)
find_package(LLVM 22.1.8 EXACT CONFIG REQUIRED)
if(TARGET LLVM)
  message(FATAL_ERROR "the static LLVM package exports the shared LLVM target")
endif()
# The components fsim's code generator links.
llvm_map_components_to_libnames(llvm_libs core executionengine native
  nativecodegen object orcjit passes runtimedyld support targetparser)
add_executable(llvm_static_consumer main.cpp)
target_include_directories(llvm_static_consumer SYSTEM PRIVATE ${LLVM_INCLUDE_DIRS})
target_compile_features(llvm_static_consumer PRIVATE cxx_std_17)
target_link_libraries(llvm_static_consumer PRIVATE ${llvm_libs})
'@
Set-Content -Path "$staticSource/main.cpp" -Encoding ascii -Value @'
#include <llvm/Config/llvm-config.h>
#include <llvm/ExecutionEngine/Orc/LLJIT.h>
#include <llvm/IR/Constants.h>
#include <llvm/IR/LLVMContext.h>
#include <llvm/IR/Type.h>
#include <llvm/Support/TargetSelect.h>
#include <llvm/Support/raw_ostream.h>
int main() {
    llvm::InitializeNativeTarget();
    llvm::InitializeNativeTargetAsmPrinter();
    llvm::LLVMContext context;
    auto* constant = llvm::ConstantInt::get(llvm::Type::getInt32Ty(context), 7);
    llvm::raw_ostream* stream = &llvm::outs();
    auto* file = dynamic_cast<llvm::raw_fd_ostream*>(stream);
    auto jit = llvm::orc::LLJITBuilder().create();
    const bool jit_created = static_cast<bool>(jit);
    if (!jit_created) {
        llvm::consumeError(jit.takeError());
    }
    llvm::outs() << "llvm=" << LLVM_VERSION_STRING
                 << " value=" << constant->getZExtValue()
                 << " rtti=" << (file != nullptr) << " jit=" << jit_created << "\n";
    return constant->getZExtValue() == 7 && file != nullptr ? 0 : 1;
}
'@
$staticBuild = Join-Path $work "llvm-static-consumer-build"
Run "cmake" @('-S', $staticSource, '-B', $staticBuild, '-G', 'Ninja',
  "-DCMAKE_CXX_COMPILER=$bin/clang++.exe",
  "-DLLVM_DIR=$root/llvm-static/lib/cmake/llvm") | Out-Null
Run "cmake" @('--build', $staticBuild) | Out-Null
$imports = Run "$bin/llvm-readobj.exe" @('--coff-imports', "$staticBuild/llvm_static_consumer.exe")
Check (-not ($imports -match 'libLLVM')) "the static LLVM consumer imports libLLVM:`n$imports"
$static = Run "$staticBuild/llvm_static_consumer.exe" @()
Check ($static -match 'llvm=22\.1\.8 value=7 rtti=1 jit=1') "static LLVM consumer printed: $static"

# The redistributable is the build toolchain without GPL/LGPL build tools.
$redist = Join-Path $work "redist"
Expand-Archive (Join-Path $dist "$Name-redist.zip") $redist
$redistRoot = Join-Path $redist $Name
foreach ($path in 'busybox', 'bin/mingw32-make.exe', 'bin/gendef.exe', 'bin/widl.exe') {
  Check (-not (Test-Path (Join-Path $redistRoot $path))) "redistributable contains $path"
}
foreach ($path in 'bin/clang++.exe', 'bin/clang-22.exe', 'bin/ld.lld.exe', 'bin/lldb.exe',
                  'bin/lldb-dap.exe', 'bin/libLLVM-22.dll', 'bin/libc++.dll',
                  'bin/libunwind.dll', 'x86_64-w64-mingw32/lib/libucrt.a',
                  'FSIM-TOOLCHAIN.txt') {
  Check (Test-Path (Join-Path $redistRoot $path)) "redistributable lacks $path"
}
$manifest = Get-Content (Join-Path $redistRoot 'FSIM-TOOLCHAIN.txt') -Raw
Check ($manifest -match 'variant=redist') "redistributable manifest: $manifest"

Write-Host "fsim toolchain tests passed: $Name"

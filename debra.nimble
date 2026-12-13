# debra.nimble
import std/[algorithm, os, strutils]

# Package

version = "0.11.5"
author = "Elijah Shaw-Rutschman"
description =
  "Zero-overhead compatibility facade for lockfree/smr/nebr (Safe Memory Reclamation)"
license = "MIT"
srcDir = "src"
installExt = @["nim"]

# Dependencies

requires "nim >= 2.2.10"
requires "unittest2 >= 0.2.0"
requires "lockfree >= 0.6.6 & < 0.7.0"
requires "typestates >= 0.14.0 & < 0.15.0"

# Bounded test runner
#
# std/unittest has no per-test timeout, so every suite runs under a wall-clock
# bound enforced here. Compilation is unbounded; execution is wrapped in GNU
# `timeout --kill-after=10 <secs>` with stdin redirected from the null device so
# a suite can never block on a TTY read. Without GNU `timeout`/`gtimeout` (stock
# macOS, Windows) it falls back to scripts/bounded_run.nim, a portable Nim
# runner with the same semantics; `DEBRA_FORCE_PORTABLE_TIMEOUT=1` forces
# that fallback. Override the budget with
# `DEBRA_TEST_TIMEOUT=<secs>`; `=0` disables the bound for
# local debugging only.

const
  DefaultSuiteTimeoutSec = 300
  TimeoutEnvVar = "DEBRA_TEST_TIMEOUT"
  ForcePortableEnvVar = "DEBRA_FORCE_PORTABLE_TIMEOUT"

proc suiteTimeoutSec(default: int): int =
  if not existsEnv(TimeoutEnvVar):
    return default
  let raw = getEnv(TimeoutEnvVar).strip()
  try:
    result = parseInt(raw)
  except ValueError:
    quit("ERROR: " & TimeoutEnvVar & "='" & raw & "' is not an integer", 1)
  if result < 0:
    quit("ERROR: " & TimeoutEnvVar & " must be >= 0 (got " & raw & ")", 1)

proc gnuTimeoutExe(): string =
  ## Resolve a GNU-compatible `timeout` (empty when absent or when the portable
  ## runner is forced). Windows' `timeout.exe` fails the `--version` probe.
  if getEnv(ForcePortableEnvVar) == "1":
    return ""
  for candidate in ["gtimeout", "timeout"]:
    let exe = findExe(candidate)
    if exe.len > 0 and gorgeEx(quoteShell(exe) & " --version").exitCode == 0:
      return exe

var portableRunnerBuilt = false

proc portableRunner(): string =
  ## Compile scripts/bounded_run.nim once per nimble invocation (nim's own
  ## cache keeps repeat builds cheap): the fallback bound for hosts without GNU
  ## `timeout` (stock macOS, Windows).
  let
    src = thisDir() / "scripts" / "bounded_run.nim"
    dir = thisDir() / "nimcache" / "tools"
  result = dir / "bounded_run" & ExeExt
  if not portableRunnerBuilt:
    mkDir dir
    # Build under a unique name, then rename into place: concurrent nimble runs
    # (e.g. `just test` + `just test-fast`) never see a half-written binary.
    # NimScript has no pid/clock: take a per-process token from the shell
    # (`$$` is the pid of that shell; cmd.exe's %RANDOM% on Windows).
    when defined(windows):
      const tokenCmd = "echo %RANDOM%%RANDOM%%RANDOM%"
    else:
      const tokenCmd = "echo $$"
    let
      token = gorgeEx(tokenCmd).output.strip()
      tmp = dir / ("bounded_run_" & token & ExeExt)
    try:
      let (output, code) =
        gorgeEx("nim c --hints:off -o:" & quoteShell(tmp) & " " & quoteShell(src))
      if code != 0:
        quit(
          "ERROR: cannot build the portable bounded runner " & src &
            "; refusing to run test suites unbounded (install GNU coreutils, or set " &
            TimeoutEnvVar & "=0 to opt out for local debugging)\n" & output,
          1,
        )
      try:
        mvFile(tmp, result)
      except OSError:
        # Windows cannot replace a running binary; the existing one is equivalent.
        if not fileExists(result):
          quit("ERROR: cannot install the portable bounded runner at " & result, 1)
    finally:
      if fileExists(tmp):
        rmFile(tmp)
    portableRunnerBuilt = true

proc pruneTestBinaries() =
  ## Remove compiled test binaries without an extension left in tests/.
  for file in listFiles("tests"):
    let (_, _, ext) = splitFile(file)
    if ext.len == 0 and file.fileExists:
      try:
        rmFile(file)
      except OSError:
        discard

proc runSuite(
    file: string,
    timeoutSec = DefaultSuiteTimeoutSec,
    extraCompileFlags = "",
    backend = "c",
    removeSourceAfterCompile = false,
) =
  ## Compile `file`, then execute it under a wall-clock bound. The compiled
  ## binary is removed afterwards whether the suite passes, fails, or times out.
  ## With `removeSourceAfterCompile` the generated source is deleted as soon as
  ## it is compiled, so it cannot outlive a killed or timed-out run.
  let
    secs = suiteTimeoutSec(timeoutSec)
    gnu =
      if secs == 0:
        ""
      else:
        gnuTimeoutExe()
    portable =
      if secs == 0 or gnu.len > 0:
        ""
      else:
        portableRunner()
    bin = thisDir() / "nimcache" / "bin" / splitFile(file).name & ExeExt
  when defined(windows):
    const devNull = "NUL"
  else:
    const devNull = "/dev/null"
  try:
    var compileCmd = "nim " & backend & " --hints:off"
    if extraCompileFlags.len > 0:
      compileCmd.add " " & extraCompileFlags
    compileCmd.add " -o:" & quoteShell(bin) & " " & quoteShell(file)
    exec compileCmd
    if removeSourceAfterCompile and fileExists(file):
      rmFile(file)
    # No early `return` in this try: on Nim >= 2.4 a `return` inside try/finally
    # trips the NimScript VM assertion `savedPC < 0` (vm.nim), so branch instead.
    if secs == 0:
      echo "WARNING: " & TimeoutEnvVar & "=0; running " & file & " unbounded"
      exec quoteShell(bin) & " < " & devNull
    elif portable.len > 0:
      # No shell constructs: the helper nulls stdin, enforces the bound and
      # prints the TIMEOUT report itself.
      exec quoteShell(portable) & " " & $secs & " " & quoteShell(file) & " " &
        quoteShell(bin)
    else:
      let bounded =
        quoteShell(gnu) & " --kill-after=10 " & $secs & " " & quoteShell(bin) & " < " &
        devNull
      when defined(windows):
        exec bounded
      else:
        # The report is assembled by printf so the literal marker never appears in
        # the command text that nimscript echoes on any non-zero exit.
        exec bounded & " || { rc=$?; if [ $rc -eq 124 ] || [ $rc -eq 137 ]; then " &
          "printf '%sOUT: %s exceeded %ss\\n' TIME " & quoteShell(file) & " " & $secs &
          " >&2; fi; exit $rc; }"
  finally:
    if fileExists(bin):
      rmFile(bin)

proc collectTestFiles(dir: string, excludeIntegration = false): seq[string] =
  if not dirExists(dir):
    return
  for file in listFiles(dir):
    let (_, name, ext) = splitFile(file)
    if ext == ".nim" and name.startsWith("t"):
      if not excludeIntegration or not name.endsWith("_integration"):
        result.add file
  sort(result)

proc testSuites(): seq[string] =
  ## Nim convention: test modules are `tests/t*.nim` (e.g. `test_foo.nim`, `tfoo.nim`)
  ## and optional pure unit suites under `tests/unit/t*.nim`.
  result = collectTestFiles("tests")
  result.add collectTestFiles("tests/unit")
  sort(result)

proc unitTestSuites(): seq[string] =
  ## Collect pure unit test suites: `tests/unit/t*.nim` if present and non-empty,
  ## otherwise `tests/t*.nim` excluding `*_integration.nim`.
  result = collectTestFiles("tests/unit")
  if result.len == 0:
    result = collectTestFiles("tests", excludeIntegration = true)

proc runBundledSuites(
    files: seq[string], bundleName = "megatest", timeoutSec = DefaultSuiteTimeoutSec
) =
  ## Bundle unit test suites into a temporary driver and run under `runSuite`.
  if files.len == 0:
    quit("ERROR: no unit test suites found in tests/ or tests/unit/", 1)
  let cacheDir = thisDir() / "nimcache"
  mkDir(cacheDir)
  let driver = cacheDir / bundleName & ".nim"
  var body = ""
  for file in files:
    var modPath = file.changeFileExt("").replace('\\', '/')
    if modPath.startsWith("tests/"):
      modPath = modPath["tests/".len .. ^1]
    body.add "import \"" & modPath & "\"\n"
  let
    testsDir = thisDir() / "tests"
    srcDir = thisDir() / "src"
  var extraFlags = "--path:" & quoteShell(testsDir) & " --path:" & quoteShell(srcDir)
  writeFile(driver, body)
  try:
    runSuite(driver, timeoutSec, extraFlags, removeSourceAfterCompile = true)
  finally:
    if fileExists(driver):
      rmFile(driver)

# Tasks

task test,
  "Run tests with all memory managers (each suite bounded by a wall-clock timeout)":
  try:
    for mm in ["orc", "arc", "atomicArc", "refc"]:
      echo "Testing with --mm:" & mm
      runSuite(
        "tests/test.nim",
        extraCompileFlags = "--mm:" & mm & " --threads:on --path:src -d:testing",
      )
    # The C++ backend is skipped on Windows: Nim's cpp codegen emits
    # C99-style designated initializers (`.field = value`) which MSVC's
    # C++ frontend only accepts under `/std:c++20`, and `/std:c++20`
    # introduces stricter `const char[N]` -> `char*` rules that Nim's
    # emitted code (in `system/exceptions`, `std/private/threadtypes`,
    # etc.) violates. Both issues are upstream Nim/MSVC compatibility
    # gaps, not nim-debra bugs; the C backend with all four MMs covers
    # the same SMR semantics on Windows.
    when not defined(windows):
      echo "Testing C++ backend"
      runSuite(
        "tests/test.nim",
        extraCompileFlags = "--threads:on --path:src -d:testing",
        backend = "cpp",
      )
    else:
      echo "Skipping C++ backend on Windows (Nim+MSVC designated-initializer / C++20 incompat)"
    # Negative compile-time test: must run via `nim check` because it asserts
    # (via `compiles`) that DSL symbols are NOT reachable from `debra/atomics`
    # alone. Wiring it into `tests/test.nim` would force the DSL to be imported
    # transitively and defeat the test.
    echo "[nim check] verifying tests/t_atomics_dsl_negative.nim - DSL must NOT leak into debra/atomics core"
    exec "nim check --threads:on --hints:off --warnings:off --path:src tests/t_atomics_dsl_negative.nim"
    echo "[nim check] passed: DSL boundary intact"
    echo "[should_fail] verifying compile-fail tests for PinnedScope + CFG analyzer"
    runSuite(
      "tests/should_fail/runner.nim", extraCompileFlags = "--warnings:off --path:src"
    )
    echo "[should_fail] passed: PinnedScope =copy + CFG-terminal substrings pinned"
    echo "All backends passed!"
  finally:
    pruneTestBinaries()

task testFast, "Run the unit suite as a single bundled binary (bounded timeout)":
  # nim-debra's unit suites are aggregated by tests/test.nim; the other
  # tests/t*.nim files are negative/compile-fail harnesses that must not be
  # bundled, so the bundle is just tests/test.nim under the default MM.
  try:
    runBundledSuites(@["tests/test.nim"])
  finally:
    pruneTestBinaries()

task testExamples, "Compile and run all example files (each bounded by a timeout)":
  # KNOWN_GAP (v0.10.0, Windows orc/c): `reclamation_background` exits cleanly
  # ("Background reclamation example completed successfully") but then SIGSEGVs
  # at process teardown inside Nim's `lib/system/alloc.nim:addToSharedFreeList`
  # (orc shared-free-list shutdown race in multithreaded reclamation paths).
  # The example logic is correct on all other 32 matrix cells. Tracked for
  # v0.10.1 follow-up; in the meantime CI sets
  # `DEBRA_SKIP_EXAMPLE_RECLAMATION_BACKGROUND=1` on the windows-2022 / orc / c
  # cell to keep the matrix green.
  let skipReclamationBg = getEnv("DEBRA_SKIP_EXAMPLE_RECLAMATION_BACKGROUND") == "1"
  for file in listFiles("examples"):
    if file.endsWith(".nim"):
      if skipReclamationBg and file.endsWith("reclamation_background.nim"):
        echo "Skipping: ",
          file, " (DEBRA_SKIP_EXAMPLE_RECLAMATION_BACKGROUND=1; see KNOWN_GAP)"
        continue
      echo "Testing: ", file
      runSuite(file, extraCompileFlags = "--threads:on --path:src")
  echo "All examples passed!"

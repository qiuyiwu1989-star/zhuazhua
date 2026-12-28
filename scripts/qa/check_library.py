"""Compile the real library sources and run a small, explicit set of local tests."""

import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile


SUITES = ("HighlightLibraryTests", "QuoteArchiveTests", "QuoteSelectionTests",
          "ShortcutTests", "ResearchTopicTests", "LibraryItemTests",
          "TopicSuggestionsTests", "TopicBriefTests", "ResearchReviewTests", "AppUpdateTests")
TESTS = Path("Tests/CaptureTests")
SOURCES = Path("Sources/Tendedero")
SUPPORT = Path("scripts/qa/LibraryAssertions.swift")


def prepare_suite(name, work):
    path = TESTS / (name + ".swift")
    text = path.read_text(encoding="utf-8")
    if not re.search(rf"\bclass\s+{name}\s*:\s*XCTestCase\b", text):
        raise SystemExit(f"Missing XCTestCase {name} in {path}")
    # Never silently omit methods the fallback runner cannot invoke.
    names = re.findall(r"\bfunc\s+(test\w*)\b", text)
    signatures = re.findall(r"\bfunc\s+(test\w*)\s*\(\s*\)\s*(async\s*)?(throws\s*)?\{", text)
    if not names or len(set(names)) != len(names) or names != [s[0] for s in signatures]:
        raise SystemExit(f"Expected unique, zero-argument test methods in {path}")
    if re.search(r"\.general\b|\.shared\b|UserDefaults\.standard\b|NSHomeDirectory\(|homeDirectoryForCurrentUser", text):
        raise SystemExit(f"{path} must use isolated fixtures, never global stores or pasteboards")

    # Compile in the same module. Redirect only fixture locations, never assertions.
    text = text.replace("import XCTest", "import Foundation").replace("@testable import Tendedero", "")
    text = text.replace("FileManager.default.temporaryDirectory", "qaScratch")
    text = text.replace("UserDefaults(suiteName: UUID().uuidString)!",
                        "UserDefaults(suiteName: qaScratch.appendingPathComponent(UUID().uuidString).path)!")
    if re.search(r"UserDefaults\(suiteName:\s*(?!\s*qaScratch\b)\S", text):
        raise SystemExit(f"{path} must use temporary preference suites")
    (work / path.name).write_text(text, encoding="utf-8")
    calls = []
    for method, asynchronous, throwing in signatures:
        modifiers = ("try " if throwing else "") + ("await " if asynchronous else "")
        calls.append(f'await runCase({name}(), "{name}.{method}") {{ {modifiers}$0.{method}() }}')
    return calls


def run(work):
    suites = list(SUITES)
    if (TESTS / "ResearchDeskTests.swift").is_file():
        suites.append("ResearchDeskTests")
    calls = [call for suite in suites for call in prepare_suite(suite, work)]
    cases = "\n        ".join(calls)
    (work / "LibraryRunner.swift").write_text(f"""
@main
struct LibraryRunner {{
    @MainActor static func main() async {{
        {cases}
        finishRun(suites: {len(suites)}, expected: {len(calls)})
    }}
}}
""", encoding="utf-8")

    home, scratch = work / "home", work / "fixtures"
    (home / "Library/Preferences").mkdir(parents=True)
    scratch.mkdir()
    env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", TMPDIR=str(scratch) + "/",
               HOME=str(home), CFFIXED_USER_HOME=str(home), QA_SCRATCH=str(scratch),
               CLANG_MODULE_CACHE_PATH=str(work / "clang"))
    for key in ("SDKROOT", "DEVELOPER_DIR"):
        if key in os.environ:
            env[key] = os.environ[key]
    # Build for the current Mac only. Exclude the NSApplication entry point.
    sources = sorted(p for p in SOURCES.glob("*.swift") if p.name != "main.swift")
    executable = work / "library-check"
    command = ["/usr/bin/swiftc", "-target", platform.machine() + "-apple-macosx14.0",
               "-swift-version", "5", "-Onone", "-j", "4", "-parse-as-library",
               "-module-name", "Tendedero", "-module-cache-path", work / "modules",
               "-o", executable, SUPPORT, *sorted(work.glob("*.swift")), *sources]
    print(f"Standalone Swift checks: {len(suites)} suites, {len(calls)} tests", flush=True)
    subprocess.run(command, env=env, check=True)
    # Guard against an accidental production write even if a future fixture
    # forgets to inject a directory. Named NSPasteboards remain available.
    # NSString atomic writes use Darwin's own TemporaryItems even with TMPDIR set.
    system_temp = subprocess.check_output(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], text=True).strip()
    atomic = Path(system_temp).resolve() / "TemporaryItems"
    policy = """(version 1)
        (allow default)
        (deny network-outbound)
        (deny file-write* (require-not (require-any
            (subpath (param "FIXTURES")) (subpath (param "ATOMIC")))))"""
    result = subprocess.run(["/usr/bin/sandbox-exec", "-D", f"FIXTURES={work}",
                             "-D", f"ATOMIC={atomic}", "-p", policy, executable],
                            cwd=work, env=env, timeout=120, stdout=subprocess.PIPE, text=True)
    print(result.stdout, end="")
    result.check_returncode()
    if len(re.findall(r"^PASS ", result.stdout, flags=re.MULTILINE)) != len(calls):
        raise SystemExit("Runner exited early or did not execute every test")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        with tempfile.TemporaryDirectory(prefix="zhuazhua-library-") as directory:
            run(Path(directory).resolve())
    except subprocess.CalledProcessError as exc:
        raise SystemExit(f"Library checks failed ({exc.returncode})") from None

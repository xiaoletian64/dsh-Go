"""Portable tests for the Windows runner and installer handoff.

Free Pascal uses stubs for Win32 and Inno. The network policy needs only C++17.
"""

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


STUBS = """
program Handoff;
{$mode delphi}
uses SysUtils;
const
  SYNCHRONIZE = $00100000;
  mbError = 1;
  MB_OK = 0;
var
  Pid, OpenError, WaitMs, Closes, Alerts: Integer;
  Status: DWORD;

function ExpandConstant(S: String): String;
begin Result := IntToStr(Pid); end;
function OpenProcess(Access: DWORD; Inherit: Boolean; Id: DWORD): THandle;
begin
  if OpenError = 0 then Result := 42 else Result := 0;
end;
function DLLGetLastError: Longint;
begin Result := OpenError; end;
function WaitForSingleObject(Handle: THandle; Ms: DWORD): DWORD;
begin WaitMs := Ms; Result := Status; end;
function CloseHandle(Handle: THandle): Boolean;
begin Inc(Closes); Result := True; end;
function CustomMessage(S: String): String;
begin Result := S; end;
procedure MsgBox(Message: String; Kind, Buttons: Integer);
begin Inc(Alerts); end;
procedure Log(Message: String);
begin WriteLn(Message); end;
"""

CASES = """
procedure Check(Id, Error: Integer; WaitCode: DWORD;
    Expected: Boolean; ExpectedWait, ExpectedCloses, ExpectedAlerts: Integer);
begin
  Pid := Id; OpenError := Error; Status := WaitCode;
  WaitMs := 0; Closes := 0; Alerts := 0;
  if InitializeSetup <> Expected then Halt(1);
  if WaitMs <> ExpectedWait then Halt(2);
  if Closes <> ExpectedCloses then Halt(3);
  if Alerts <> ExpectedAlerts then Halt(4);
end;
begin
  Check(0, 0, 0, True, 0, 0, 0);                 // ordinary setup
  Check(101, 87, 0, True, 0, 0, 0);              // already exited
  Check(101, 0, 0, True, 30000, 1, 0);           // exits during wait
  Check(101, 0, 258, False, 30000, 1, 1);        // WAIT_TIMEOUT
  Check(101, 0, $FFFFFFFF, False, 30000, 1, 1);  // WAIT_FAILED
  Check(101, 5, 0, False, 0, 0, 1);              // access denied
end.
"""


ROOT = Path(__file__).resolve().parents[1]


class WindowsRunnerTest(unittest.TestCase):
    @unittest.skipUnless(shutil.which("c++"), "C++17 is required for the WebView2 policy test")
    def test_webview_origin(self):
        source = ROOT / "app/windows/runner/windows_dsh_web_policy_test.cpp"
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp, "web_policy")
            subprocess.run(["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror", source, "-o", target], check=True)
            subprocess.run([target], check=True)


    @unittest.skipUnless(shutil.which("fpc"), "Free Pascal is required to run the handoff simulation")
    def test_wait_before_install(self):
        source = (ROOT / "tooling/desktop/installer.iss").read_text(encoding="utf-8-sig")
        body = source[source.index("function InitializeSetup:"):source.index("function QuotePs(")]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "handoff.pas")
            path.write_text(STUBS + body + CASES, encoding="utf-8")
            subprocess.run(["fpc", path.name], cwd=tmp, check=True)
            subprocess.run([str(Path(tmp, "handoff"))], cwd=tmp, check=True)


if __name__ == "__main__":
    unittest.main()

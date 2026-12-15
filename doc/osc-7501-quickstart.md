# Know when to come back to a terminal tab

## Find the agent waiting for you

You leave an agent writing tests and switch to another tab. Twenty minutes
later you discover it spent nineteen of them waiting for your permission.
The sidebar can show you **which tab needs an answer** while you work elsewhere.

![The active PowerShell simulation is running tests at 55%. The background Pi tab shows Waiting for input.](images/pi-waiting-for-input.png)

Here, Pi is waiting for a test-suite choice in an extension dialog. The
PowerShell simulation stays in view. You can answer Pi without interrupting it.

1. Press <kbd>Ctrl+Shift+S</kbd> to show the [sidebar](../README.md#sidebar).
   In its display options, enable **Agent status** for open tabs.
2. Start a task in a supported CLI and switch tabs. For example, ask your
   coding agent to review a change and run the relevant tests. Keep your
   usual approval settings.
3. Watch the original tab. If the agent pauses for input, look for
   **Waiting for input** or **Permission requested**. Select that tab and
   answer in the CLI. When the agent resumes, its status can return to **Active**.

**What will you see?** Claude Code and Codex can signal that they're waiting.
Pi and Crush can also say what they're waiting for. Intelligent Terminal reads
the status the CLI sends using OSC 7501, not the words it prints. A question
in a chat reply alone won't trigger an alert. See [what each version
reports](program-status.md#agent-adoption-evidence).

## Make your script ask for attention

Your tests passed. Should the release script publish a preview? Instead of
checking the build tab every few minutes, have the script tell you when
it's time to decide. **All you need for this demo is PowerShell 7.**

Open two tabs. In the sidebar, show **Agent status** and turn off **Agents only**
so ordinary shells are visible. Paste this whole block into **PowerShell 7**
in the first tab, then switch to the second. This simulates a release without
building or publishing anything.

```powershell
& {
    function Show-Step($State, $Text) {
        $msg = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
        [Console]::Write("`e]7501;id=preview:state=${State}:msg=$msg`e\")
    }
    Show-Step 'working:progress=50' 'Running tests'
    Start-Sleep 5
    Show-Step 'blocked:kind=permission' 'Publish the preview?'
    $answer = Read-Host 'Publish the preview? (simulation) [y/N]'
    if ($answer -eq 'y') {
        Show-Step done 'Preview published (simulation)'
    } else {
        Show-Step done 'Tests passed; publish skipped'
    }
}
```

Watch the first tab change from **Active 50% · Running tests** to
**Permission requested · Publish the preview?** Return to the first tab.
It's still waiting. Press Enter to skip or type `y` and press Enter to
simulate publishing. The script reports completion either way.

### Try the interactive release dashboard

Want to see what happens when a publish fails? Download either standalone
file with GitHub's **Download raw file** button. Run the matching command
from the download folder, or try both in separate tabs.

**[PowerShell 7](samples/program-status.ps1)**

```powershell
pwsh -NoProfile -File .\program-status.ps1
```

**[Python 3](samples/program-status.py)**

```shell
python program-status.py
```

![PowerShell shows Error: Publish failed. Python shows Permission requested while the dashboard waits at 80% for a decision.](images/script-permission-request.png)

To reproduce the screenshot, type `f` and press Enter in PowerShell, then
switch to Python. The sidebar keeps the failure visible while Python waits
for approval. Type `y` and press Enter to simulate success, or press Enter
alone to skip. At the result, type `r` and press Enter to replay, or press
Enter alone to clear the demo's status and exit.

### Put it in your own workflow

The dashboard and the sidebar use the same events. To adapt the PowerShell
example, keep `Show-Step` and the task ID, then move the calls next to the
work your script already does:

| When | What to report |
| --- | --- |
| Starting tests | `Show-Step working 'Running tests'` (omit the percentage if unknown) |
| A test fails | `Show-Step error 'Tests failed'` before returning the failing exit code |
| About to ask for approval | `Show-Step 'blocked:kind=permission' 'Publish the preview?'` before your existing prompt |
| Approved and publishing | `Show-Step working 'Publishing preview'` |
| Publish succeeds | `Show-Step done 'Preview published'` |

These updates use [OSC 7501](https://www.superlogical.com/rex/docs/build/program-status).
The script still asks for and enforces approval. Reporting a state does neither.
Over SSH the sequences must reach your local terminal; multiplexers such as
tmux can filter them.

In Bash, paste this **whole block**. It reports a checkpoint,
then waits for your input. The `msg` field is the text `Running tests` encoded
as base64 UTF-8. OSC only reports the state; `read` is what pauses the script.

```bash
{
  printf '\033]7501;id=demo:state=working:progress=50:msg=UnVubmluZyB0ZXN0cw==\033\\'
  sleep 2
  printf '\033]7501;id=demo:state=blocked:kind=permission\033\\'
  read -r -p 'Press Enter to clear the demo: ' answer
  printf '\033]7501;id=demo:state=clear\033\\'
}
```

Send `state=done` on success or `state=error` on failure. Use `clear` to
remove a result, not immediately after reporting it. Keep reports inside the
running script: a new shell prompt can clear transient states.
See the [protocol examples](https://www.superlogical.com/rex/docs/build/program-status#examples)
and [how status and attention work](program-status.md).

## If you can't change the program

The [sample PowerShell integration](samples/osc-7501-shell-integration.ps1) reports when a foreground command starts and whether it succeeds or fails. You run commands normally. The shell can't tell whether a program is halfway through a build or waiting for approval.

To try the sample in PowerShell 7 on Windows:

1. In an Intelligent Terminal PowerShell tab, run `Select-String -LiteralPath $PROFILE -Pattern 'shell-integration_v'` to find the script your profile loads. If there's no entry, [install shell integration](configuring-shell-integration-autofix.md#enabling-shell-integration) first.
2. If the entry points to `PowerShell\shell-integration_v15.ps1` under your Documents folder, back up that file, then replace it with the linked sample, keeping the installed filename. **Do not replace `$PROFILE` itself.** The sample is based on v15; don't overwrite a different version with it.
3. Open a new PowerShell tab, run `Start-Sleep -Seconds 10`, then switch to another tab before the command finishes. Watch the original tab in the sidebar: **Working** changes to **Completed**. Returning to the original tab acknowledges the result. If you stay in that tab, the result is acknowledged immediately and you may see **Idle** instead.

To undo the change, restore the backup and open a new tab. A future integration update may switch your profile to a newer script.

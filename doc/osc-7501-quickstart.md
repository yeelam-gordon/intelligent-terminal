# See program status in the Intelligent Terminal sidebar

## Try it in two tabs

Start a simulated release in one tab and keep working in another. The same
script draws a progress bar **inside the tab** and reports its state **in the
sidebar**. Nothing is actually built or published. No agent or plugin is needed.

1. Show the sidebar with <kbd>Ctrl+Shift+S</kbd>. Enable **Agent status**
   for open tabs and turn off **Agents only** so you can see ordinary shells.
2. Download either standalone file using GitHub's **Download raw file** button.
   Run the matching command from the folder where you saved it.

   **[PowerShell 7](samples/program-status.ps1)**

   ```powershell
   pwsh -NoProfile -File .\program-status.ps1
   ```

   **[Python 3](samples/program-status.py)**

   ```shell
   python program-status.py
   ```

3. Switch tabs. Watch the first tab change from **Building** to **Running tests**
   to **Permission requested**. Return to it and try the choices below.

```text
Release preview  /  simulation

[################----] 80%
blocked | Publish the preview?

[y] Publish  [f] Simulate failure  [Enter] Skip
```

Type `y` or `f` and press Enter to see success or failure. Press Enter alone
to skip publishing. At the result, type `r` and press Enter to replay, or
press Enter alone to clear the demo's status and exit.

## Add status to your own script

Write an [OSC 7501](https://www.superlogical.com/rex/docs/build/program-status)
sequence to the terminal when your program changes state. This works over SSH
if the sequence reaches your local terminal. Multiplexers such as tmux may
filter it.

Paste this **whole block** into PowerShell 7. Leave the question unanswered
while you switch tabs, then come back and enter a project name.

```powershell
& {
    [Console]::Write("`e]7501;id=demo:state=blocked:kind=question`a")
    $name = Read-Host 'What is the project name?'
    [Console]::WriteLine("Project: $name")
    [Console]::Write("`e]7501;id=demo:state=clear`a")
}
```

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
See the [protocol examples](https://www.superlogical.com/rex/docs/build/program-status#examples),
[how status and attention work](program-status.md)
and [what Claude Code, Codex, Pi and Crush report](program-status.md#agent-adoption-evidence).

## If you can't change the program

The [sample PowerShell integration](samples/osc-7501-shell-integration.ps1) reports when a foreground command starts and whether it succeeds or fails. You run commands normally. The shell can't tell whether a program is halfway through a build or waiting for approval.

To try the sample in PowerShell 7 on Windows:

1. In an Intelligent Terminal PowerShell tab, run `Select-String -LiteralPath $PROFILE -Pattern 'shell-integration_v'` to find the script your profile loads. If there's no entry, [install shell integration](configuring-shell-integration-autofix.md#enabling-shell-integration) first.
2. If the entry points to `PowerShell\shell-integration_v15.ps1` under your Documents folder, back up that file, then replace it with the linked sample, keeping the installed filename. **Do not replace `$PROFILE` itself.** The sample is based on v15; don't overwrite a different version with it.
3. Open a new PowerShell tab, run `Start-Sleep -Seconds 10`, then switch to another tab before the command finishes. Watch the original tab in the sidebar: **Working** changes to **Completed**. Returning to the original tab acknowledges the result. If you stay in that tab, the result is acknowledged immediately and you may see **Idle** instead.

To undo the change, restore the backup and open a new tab. A future integration update may switch your profile to a newer script.

# Self-hosted Windows runner (`mos-builder`)

`build.yml` and `release.yml` run their Windows legs (`x86_64-pc-windows-msvc`)
on GitHub's `windows-2025` runners by default. A GitHub-hosted job may run for
at most 6 hours on any plan; a self-hosted runner has no such limit and, on a
desktop machine, builds the toolchain in a fraction of the time. This page sets
one up (PLAN.md §11: optional self-hosted runner labelled `mos-builder`).

It needs admin rights on the repository (registering a runner, setting a
repository variable).

## How the workflows use it

- The repository variable `WINDOWS_RUNNER` switches it on. It holds the runner
  labels as JSON, e.g. `["self-hosted","Windows","X64","mos-builder"]`. Unset,
  the Windows legs use `windows-2025` as before.
- Pull requests always use `windows-2025`: code from forks never runs on the
  self-hosted machine. Pushes to `main`, manual dispatches and releases use it.
- `WORK` and `CACHE` come from `MOS_BUILDER_ROOT` (the runner's `.env`) and
  persist between runs: the LLVM install, the SDK and the stage0 downloads are
  reused. Rust is still rebuilt almost entirely, because `apply.sh` re-applies
  the patches and so rewrites the patched files (seen: stage 1 took 17 and
  32 min on two runs of one 16-thread machine). `release.yml` also deletes the
  Rust build tree first (keeping `build/cache`), so releases build from scratch.
- `actions/setup-python` is skipped there; the machine's Python is used.
- One runner runs one job at a time: the legs of a run queue up. A job waits up
  to 24 h for the runner to come online, then fails; unset `WINDOWS_RUNNER` when
  the machine will be off for long.

## Prerequisites

The same as building locally (README, "Building the toolchain on Windows"):
Visual Studio 2022 or Build Tools with the x64 C++ tools and a Windows SDK,
Git for Windows, Python >= 3.11 on `PATH` of the account the runner runs as,
optionally 7-Zip. About 150 GB free on the drive of `MOS_BUILDER_ROOT`, and a
Microsoft Defender exclusion for that directory and the runner's directory (the
build writes hundreds of thousands of files).

## Setup

In PowerShell, as the account the runner should run as (`<owner>/<repo>` is the
repository, `E:\rms` an example root):

```powershell
# 1. The runner, verified against the sha256 shown on its release page
#    (https://github.com/actions/runner/releases).
mkdir E:\rms\actions-runner; cd E:\rms\actions-runner
$v = '2.339.0'
Invoke-WebRequest "https://github.com/actions/runner/releases/download/v$v/actions-runner-win-x64-$v.zip" -OutFile runner.zip
(Get-FileHash runner.zip -Algorithm SHA256).Hash   # compare with the release page
Expand-Archive runner.zip .

# 2. Register it (the token is valid for one hour).
$token = gh api -X POST repos/<owner>/<repo>/actions/runners/registration-token -q .token
.\config.cmd --unattended --url https://github.com/<owner>/<repo> --token $token `
    --name "$env:COMPUTERNAME-mos-builder" --labels mos-builder --work _work
```

3. **`bash` must be Git Bash.** The runner runs the first `bash` on its
   `PATH` for `shell: bash`. On GitHub's images that is Git Bash; on a machine
   with WSL it is `C:\Windows\System32\bash.exe`, and every bash step fails
   at once (seen on runner 2.339.0). The runner applies each `KEY=value` line
   of the file `.env` next to `config.cmd` to its own environment, which the
   jobs inherit, so give it a `PATH` with Git Bash first (it does not read a
   `.path` file on Windows):

   ```powershell
   $p = 'C:\Program Files\Git\bin;' + [Environment]::GetEnvironmentVariable('Path','Machine') +
        ';' + [Environment]::GetEnvironmentVariable('Path','User')
   [IO.File]::WriteAllText("$PWD\.env", "MOS_BUILDER_ROOT=E:\rms\ci`nPATH=$p`n")
   ```

4. **Work root.** `MOS_BUILDER_ROOT` in the same `.env` (above): where `WORK`
   and `CACHE` live. Keep it apart from any directory you build in by hand.
   Restart the runner after changing `.env`.
5. **Start it.** Either `.\run.cmd` in a console that stays open, or as a
   Windows service (below).
6. **Switch it on:**

   ```sh
   gh variable set WINDOWS_RUNNER -R <owner>/<repo> --body '["self-hosted","Windows","X64","mos-builder"]'
   ```

   `gh variable delete WINDOWS_RUNNER -R <owner>/<repo>` switches back to
   `windows-2025`.

## As a Windows service

Run the service as the account whose Python is on `PATH` (with a per-user
Python install, your own account), not the default `NETWORK SERVICE`.

`config.cmd --runasservice` does not work with runner 2.339.0: it fails with
`PlatformNotSupportedException: ServiceController enables manipulating and
accessing Windows services and it is not applicable for other operating
systems` (the runner ships the non-Windows build of
`System.ServiceProcess.ServiceController.dll`), after registering the runner.
Create the same service by hand instead. First, give the account the right
"Log on as a service": `secpol.msc` → Local Policies → User Rights Assignment
→ Log on as a service → Add User or Group. Do not use
`secedit /configure` for that: it rewrites the whole list and drops entries
it cannot map back to a SID (seen with the localized name of
`ALL RESTRICTED SERVICES`, S-1-5-99-0). Then, in an elevated PowerShell in the
runner directory, with the runner registered (step 2) and stopped:

```powershell
$acct = "$env:COMPUTERNAME\$env:USERNAME"
$name = "actions.runner.<owner>-<repo>.$env:COMPUTERNAME-mos-builder"  # config.cmd's naming
$cred = Get-Credential $acct   # a Microsoft account: its password, not the PIN
$r = Invoke-CimMethod -ClassName Win32_Service -MethodName Create -Arguments @{
    Name = $name; DisplayName = "GitHub Actions Runner ($($name.Substring(15)))"
    PathName = "`"$PWD\bin\RunnerService.exe`""; ServiceType = [byte]16; ErrorControl = [byte]1
    StartMode = 'Automatic'; DesktopInteract = $false
    StartName = $acct; StartPassword = $cred.GetNetworkCredential().Password }
$r.ReturnValue                 # 0 = created
sc.exe config  $name start= delayed-auto
sc.exe failure $name reset= 86400 actions= restart/60000/restart/60000/restart/60000
Set-Content .service $name -NoNewline   # what config.cmd would write
Start-Service $name            # error 1069: wrong password or the right is missing
```

`RunnerService.exe` starts `Runner.Listener.exe` and restarts it after a
self-update; the runner still reads `.env`. To remove it: `Stop-Service $name;
sc.exe delete $name; Remove-Item .service`, then `.\config.cmd remove --token
<token>` (the token from `.../actions/runners/remove-token`).

## Security

The runner executes whatever the workflows on `main` and on dispatched branches
contain, with the rights of its account. Keep the repository setting "Require
approval for all outside collaborators" for fork pull requests (they are routed
to GitHub-hosted runners anyway), and give the runner an account without
access to anything it does not need.

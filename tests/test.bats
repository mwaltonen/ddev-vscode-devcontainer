#!/usr/bin/env bats

# Bats is a testing framework for Bash
# Documentation https://bats-core.readthedocs.io/en/stable/
# Bats libraries documentation https://github.com/ztombol/bats-docs

# For local tests, install bats-core, bats-assert, bats-file, bats-support
# And run this in the add-on root directory:
#   bats ./tests/test.bats
# To exclude release tests:
#   bats ./tests/test.bats --filter-tags '!release'
# For debugging:
#   bats ./tests/test.bats --show-output-of-passing-tests --verbose-run --print-output-on-failure

setup() {
  set -eu -o pipefail

  # Override this variable for your add-on:
  export GITHUB_REPO=tyler36/ddev-vscode-devcontainer

  TEST_BREW_PREFIX="$(brew --prefix 2>/dev/null || true)"
  export BATS_LIB_PATH="${BATS_LIB_PATH}:${TEST_BREW_PREFIX}/lib:/usr/lib/bats"
  bats_load_library bats-assert
  bats_load_library bats-file
  bats_load_library bats-support

  export DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." >/dev/null 2>&1 && pwd)"
  export PROJNAME="test-$(basename "${GITHUB_REPO}")"
  mkdir -p ~/tmp
  export TESTDIR=$(mktemp -d ~/tmp/${PROJNAME}.XXXXXX)
  export DDEV_NONINTERACTIVE=true
  export DDEV_NO_INSTRUMENTATION=true
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1 || true
  cd "${TESTDIR}"
  run ddev config --project-name="${PROJNAME}" --project-tld=ddev.site
  assert_success
  run ddev start -y
  assert_success
  echo "# ddev started at $(date)" >&3
}

health_checks() {
  # Do something useful here that verifies the add-on
  # ddev exec "curl -s elasticsearch:9200" | grep "${PROJNAME}-elasticsearch"
  run ddev exec "curl -s https://localhost:443/"
  assert_success

  # Ensure host ~/.gitconfig exists (e.g. in CI environments)
  if [ ! -e "${HOME}/.gitconfig" ]; then
    CREATED_HOST_GITCONFIG=1
    cat <<'EOF' > "${HOME}/.gitconfig"
[user]
	name = DDEV Test User
	email = test@ddev.site
EOF
  fi

  # Confirm the post-start hook moved DDEV's default ~/.gitconfig to /etc/gitconfig
  run ddev exec "[ ! -e ${HOME}/.gitconfig ]"
  assert_success

  snapshot_vscode_windows
  run ddev code
  assert_success

  # Wait for VS Code Dev Containers to finish attaching and copying ~/.gitconfig
  local count=0
  while [ "${count}" -lt 90 ] && ! ddev exec "[ -e ${HOME}/.gitconfig ]" 2>/dev/null; do
    count=$((count + 1))
    sleep 1
  done

  if ! ddev exec "[ -e ${HOME}/.gitconfig ]" 2>/dev/null; then
    echo "# Timed out waiting for VS Code to copy ~/.gitconfig into container" >&3
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
      echo "# Xvfb status: $(pgrep -ax Xvfb || echo 'not running')" >&3
      echo "# Code processes: $(pgrep -ax code || echo 'none')" >&3
      echo "# Container gitconfig files: $(ddev exec --user root "ls -la /root/.gitconfig ${HOME}/.gitconfig 2>&1 || true")" >&3
      echo "# Dev Containers / exthost logs:" >&3
      find "${HOME}/.config/Code/logs" -type f \( -iname '*container*.log' -o -name 'exthost.log' -o -name 'renderer.log' \) -exec tail -n 40 {} + 2>/dev/null | sed 's/^/# /' >&3 || true
    fi
  fi

  # Confirm the container ~/.gitconfig contains the host's git config entries
  HOST_GIT_SETTING="$(git config --file "${HOME}/.gitconfig" --list | grep -Ev '^(core\.autocrlf|safe\.directory)=' | head -n 1 || true)"
  if [ -n "${HOST_GIT_SETTING}" ]; then
    run ddev exec "git config --global --list"
    assert_success
    assert_output --partial "${HOST_GIT_SETTING}"
  fi

  # Confirm DDEV's default git configs are active
  run ddev exec "git config --get core.autocrlf"
  assert_success
  assert_output "input"

  run ddev exec "git config --get-all safe.directory"
  assert_success
  assert_output --partial "*"
}

snapshot_vscode_windows() {
  local snapshot_file="${TESTDIR}/vscode-windows.before"
  : > "${snapshot_file}"

  if [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/version 2>/dev/null; then
    if command -v powershell.exe >/dev/null 2>&1; then
      local ps_script='
      Add-Type @"
      using System;
      using System.Collections.Generic;
      using System.Runtime.InteropServices;
      public class Win32WindowHelper {
        public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
        [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
        [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out int lpdwProcessId);

        public static List<long> GetWindowsForPids(int[] pids) {
          var set = new HashSet<int>(pids);
          var result = new List<long>();
          EnumWindows((hWnd, lParam) => {
            if (IsWindowVisible(hWnd)) {
              int pid;
              GetWindowThreadProcessId(hWnd, out pid);
              if (set.Contains(pid)) result.Add(hWnd.ToInt64());
            }
            return true;
          }, IntPtr.Zero);
          return result;
        }
      }
"@
      $pids = [int[]]@(Get-Process Code -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
      [Win32WindowHelper]::GetWindowsForPids($pids)
      '
      powershell.exe -NoProfile -Command "${ps_script}" 2>/dev/null | tr -d '\r' > "${snapshot_file}" || true
    fi
  else
    case "$(uname -s)" in
      Darwin*)
        if command -v osascript >/dev/null 2>&1; then
          osascript -e 'tell application "Visual Studio Code" to get id of every window' 2>/dev/null | tr ',' '\n' | tr -d ' ' > "${snapshot_file}" || true
        fi
        ;;
      Linux*)
        if command -v wmctrl >/dev/null 2>&1; then
          wmctrl -l 2>/dev/null | awk '/Visual Studio Code/ {print $1}' > "${snapshot_file}" || true
        elif command -v xdotool >/dev/null 2>&1; then
          xdotool search --name "Visual Studio Code" > "${snapshot_file}" 2>/dev/null || true
        fi
        ;;
    esac
  fi
}

close_new_vscode_windows() {
  local snapshot_file="${TESTDIR}/vscode-windows.before"
  if [ ! -f "${snapshot_file}" ]; then
    return 0
  fi

  if [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/version 2>/dev/null; then
    if command -v powershell.exe >/dev/null 2>&1; then
      local known_hwnds ps_script
      known_hwnds="$(paste -sd ',' "${snapshot_file}")"
      ps_script='
      Add-Type @"
      using System;
      using System.Collections.Generic;
      using System.Runtime.InteropServices;
      public class Win32WindowCloser {
        public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
        [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
        [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out int lpdwProcessId);
        [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hWnd, uint Msg, IntPtr wParam, IntPtr lParam);

        public static List<long> GetWindowsForPids(int[] pids) {
          var set = new HashSet<int>(pids);
          var result = new List<long>();
          EnumWindows((hWnd, lParam) => {
            if (IsWindowVisible(hWnd)) {
              int pid;
              GetWindowThreadProcessId(hWnd, out pid);
              if (set.Contains(pid)) result.Add(hWnd.ToInt64());
            }
            return true;
          }, IntPtr.Zero);
          return result;
        }
      }
"@
      $known = @()
      if (-not [string]::IsNullOrEmpty($env:KNOWN_HWNDS)) {
        $known = $env:KNOWN_HWNDS.Split(",")
      }
      $toClose = @()
      for ($attempt = 0; $attempt -lt 15 -and $toClose.Count -eq 0; $attempt++) {
        $pids = [int[]]@(Get-Process Code -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id)
        $current = [Win32WindowCloser]::GetWindowsForPids($pids)
        $toClose = @($current | Where-Object { $known -notcontains $_.ToString() })
        if ($toClose.Count -eq 0) { Start-Sleep -Milliseconds 200 }
      }
      foreach ($id in $toClose) {
        [void][Win32WindowCloser]::PostMessage([IntPtr]$id, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)
      }
      for ($wait = 0; $wait -lt 25; $wait++) {
        $stillOpen = $false
        foreach ($id in $toClose) {
          if ([Win32WindowCloser]::IsWindowVisible([IntPtr]$id)) { $stillOpen = $true }
        }
        if (-not $stillOpen) { break }
        Start-Sleep -Milliseconds 200
      }
      '
      KNOWN_HWNDS="${known_hwnds}" WSLENV="KNOWN_HWNDS${WSLENV:+:$WSLENV}" powershell.exe -NoProfile -Command "${ps_script}" >/dev/null 2>&1 || true
    fi
  else
    case "$(uname -s)" in
      Darwin*)
        if command -v osascript >/dev/null 2>&1; then
          local win_id closed=0
          while IFS= read -r win_id; do
            [ -n "${win_id}" ] || continue
            if ! grep -Fxq "${win_id}" "${snapshot_file}"; then
              osascript -e "tell application \"Visual Studio Code\" to close (first window whose id is ${win_id})" >/dev/null 2>&1 || true
              closed=1
            fi
          done < <(osascript -e 'tell application "Visual Studio Code" to get id of every window' 2>/dev/null | tr ',' '\n' | tr -d ' ' || true)
          if [ "${closed}" -eq 1 ]; then sleep 1; fi
        fi
        ;;
      Linux*)
        if command -v wmctrl >/dev/null 2>&1; then
          local win_id closed=0
          while IFS= read -r win_id; do
            [ -n "${win_id}" ] || continue
            if ! grep -Fxq "${win_id}" "${snapshot_file}"; then
              wmctrl -ic "${win_id}" >/dev/null 2>&1 || true
              closed=1
            fi
          done < <(wmctrl -l 2>/dev/null | awk '/Visual Studio Code/ {print $1}' || true)
          if [ "${closed}" -eq 1 ]; then sleep 1; fi
        elif command -v xdotool >/dev/null 2>&1; then
          local win_id closed=0
          while IFS= read -r win_id; do
            [ -n "${win_id}" ] || continue
            if ! grep -Fxq "${win_id}" "${snapshot_file}"; then
              xdotool windowclose "${win_id}" >/dev/null 2>&1 || true
              closed=1
            fi
          done < <(xdotool search --name "Visual Studio Code" 2>/dev/null || true)
          if [ "${closed}" -eq 1 ]; then sleep 1; fi
        fi
        if [ -n "${GITHUB_ACTIONS:-}" ]; then
          pkill -f '/usr/share/code/code' >/dev/null 2>&1 || true
        fi
        ;;
    esac
  fi
}

teardown() {
  set -eu -o pipefail
  close_new_vscode_windows
  if [ "${CREATED_HOST_GITCONFIG:-0}" -eq 1 ]; then
    rm -f "${HOME}/.gitconfig"
  fi
  ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1
  # Persist TESTDIR if running inside GitHub Actions. Useful for uploading test result artifacts
  # See example at https://github.com/ddev/github-action-add-on-test#preserving-artifacts
  if [ -n "${GITHUB_ENV:-}" ]; then
    [ -e "${GITHUB_ENV:-}" ] && echo "TESTDIR=${HOME}/tmp/${PROJNAME}" >> "${GITHUB_ENV}"
  else
    [ "${TESTDIR}" != "" ] && rm -rf "${TESTDIR}"
  fi
}

@test "install from directory" {
  set -eu -o pipefail
  echo "# ddev add-on get ${DIR} with project ${PROJNAME} in $(pwd)" >&3
  run ddev add-on get "${DIR}"
  assert_success

  run ddev restart -y
  assert_success
  health_checks
}

# bats test_tags=release
@test "install from release" {
  set -eu -o pipefail
  echo "# ddev add-on get ${GITHUB_REPO} with project ${PROJNAME} in $(pwd)" >&3
  run ddev add-on get "${GITHUB_REPO}"
  assert_success
  
  run ddev restart -y
  assert_success
  health_checks
}

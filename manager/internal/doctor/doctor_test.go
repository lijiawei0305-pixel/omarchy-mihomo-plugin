package doctor

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"github.com/lijiawei0305-pixel/omarchy-mihomo-plugin/manager/internal/store"
)

func TestDoctorValueHelpers(t *testing.T) {
	data := map[string]any{
		"mixed-port": json.Number("7890"),
		"version":    "1.2.3",
		"meta":       map[string]any{"version": "fallback"},
	}
	if got := intAt(data, "mixed-port"); got != 7890 {
		t.Fatalf("intAt = %d, want 7890", got)
	}
	if got := firstString(data, "missing", "version"); got != "1.2.3" {
		t.Fatalf("firstString = %q, want 1.2.3", got)
	}
	if got := firstString(data, "meta.version"); got != "fallback" {
		t.Fatalf("nested firstString = %q, want fallback", got)
	}
}

func TestSystemProxyUsesConfiguredLoopback(t *testing.T) {
	listener, err := net.Listen("tcp6", "[::1]:0")
	if err != nil {
		t.Skipf("IPv6 loopback unavailable: %v", err)
	}
	defer listener.Close()
	port := listener.Addr().(*net.TCPAddr).Port
	ctl := writeExecutable(t, "#!/bin/sh\necho '{\"enabled\":true,\"host\":\"::1\",\"port\":"+strconv.Itoa(port)+"}'\n", 0o700)
	t.Setenv("MIHOMO_CTL", ctl)
	var report Report
	addSystemProxyCheck(&report, map[string]any{"mixed-port": port})
	check := findCheck(t, report, "systemProxy")
	if check.Status != "ok" || check.Message != listener.Addr().String() {
		t.Fatalf("systemProxy = %#v", check)
	}
}

func TestDoctorNetworkValues(t *testing.T) {
	report := Report{}
	addNetworkChecks(&report, map[string]any{
		"mixed-port": float64(7890),
		"tun": map[string]any{
			"enable": true,
			"stack":  "gvisor",
			"device": "mihomo",
		},
		"dns": map[string]any{
			"enable":        true,
			"enhanced-mode": "fake-ip",
		},
	})
	checks := map[string]Check{}
	for _, check := range report.Checks {
		checks[check.ID] = check
	}
	if checks["tunEnabled"].Status != "ok" || checks["dnsEnabled"].Status != "ok" {
		t.Fatalf("network checks = %#v", checks)
	}
	if checks["httpProxyPort"].Message != "7890" {
		t.Fatalf("proxy port check = %#v", checks["httpProxyPort"])
	}
}

func TestDisabledTUNIsInformationalAndSkipsInterfaceProbe(t *testing.T) {
	report := Report{}
	addNetworkChecks(&report, map[string]any{
		"tun": map[string]any{"enable": false},
		"dns": map[string]any{"enable": true, "enhanced-mode": "fake-ip"},
	})
	checks := map[string]Check{}
	for _, check := range report.Checks {
		checks[check.ID] = check
	}
	if checks["tunEnabled"].Status != "info" {
		t.Fatalf("disabled TUN status = %#v", checks["tunEnabled"])
	}
	if _, ok := checks["tunInterface"]; ok {
		t.Fatal("disabled TUN should not probe for an interface")
	}
}

func TestDNSChecksFallBackToRuntimeConfig(t *testing.T) {
	report := Report{}
	addNetworkChecksWithRuntime(&report, map[string]any{
		"tun": map[string]any{"enable": false},
	}, map[string]any{
		"dns": map[string]any{"enable": true, "enhanced-mode": "fake-ip"},
	})
	checks := map[string]Check{}
	for _, check := range report.Checks {
		checks[check.ID] = check
	}
	if checks["dnsEnabled"].Status != "ok" || checks["dnsMode"].Message != "fake-ip" {
		t.Fatalf("DNS runtime fallback = %#v", checks)
	}
}

func TestFirewallSensitiveTUNStack(t *testing.T) {
	if stack, ok := firewallSensitiveTUNStack(map[string]any{
		"tun": map[string]any{"enable": true, "stack": "mixed"},
	}); !ok || stack != "mixed" {
		t.Fatalf("mixed TUN stack = %q, %v", stack, ok)
	}
	if _, ok := firewallSensitiveTUNStack(map[string]any{
		"tun": map[string]any{"enable": true, "stack": "gvisor"},
	}); ok {
		t.Fatal("gvisor should not trigger a firewall compatibility hint")
	}
	if _, ok := firewallSensitiveTUNStack(map[string]any{
		"tun": map[string]any{"enable": true, "stack": "mips"},
	}); ok {
		t.Fatal("mips should not trigger a firewall compatibility hint")
	}
	if _, ok := firewallSensitiveTUNStack(map[string]any{
		"tun": map[string]any{"enable": false, "stack": "system"},
	}); ok {
		t.Fatal("disabled TUN should not trigger a firewall compatibility hint")
	}
}

func TestFirewallTUNPreflightDefaultsToMips(t *testing.T) {
	report := Report{}
	addFirewallTUNPreflightCheck(&report, "")
	if len(report.Checks) != 1 {
		t.Fatalf("preflight checks = %#v", report.Checks)
	}
	if report.Checks[0].ID != "firewallTunCompatibility" || report.Checks[0].Status != "ok" || report.Checks[0].Message != "mips" {
		t.Fatalf("preflight check = %#v", report.Checks[0])
	}
}

func TestFirewallTUNPreflightAcceptsGVisor(t *testing.T) {
	report := Report{}
	addFirewallTUNPreflightCheck(&report, "  GVISOR ")
	if len(report.Checks) != 1 {
		t.Fatalf("preflight checks = %#v", report.Checks)
	}
	if report.Checks[0].ID != "firewallTunCompatibility" || report.Checks[0].Status != "ok" || report.Checks[0].Message != "gvisor" {
		t.Fatalf("preflight check = %#v", report.Checks[0])
	}
}

func TestDoctorAndTUNPreflightUseSameExecutable(t *testing.T) {
	dir := t.TempDir()
	for name, script := range map[string]string{
		"mihomo": "exit 0",
		"mihomo-ctl": `case "$1" in
  coreinfo) echo "$CORE_INFO" ;;
  *) echo '{}' ;;
esac`,
		"getcap": `printf '%s cap_net_admin,cap_net_raw=ep\n' "$1"`,
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte("#!/bin/sh\n"+script+"\n"), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("PATH", dir)
	t.Setenv("MIHOMO_CTL", filepath.Join(dir, "mihomo-ctl"))
	installed := filepath.Join(dir, "mihomo")
	custom := writeExecutable(t, "#!/bin/sh\n", 0o700)
	for _, tc := range []struct {
		name, info, override, want string
	}{
		{"hidden executable", `{"pid":2147483647,"exe":""}`, "", installed},
		{"configured command", `{"exe":""}`, "mihomo", installed},
		{"configured fallback", `{"exe":""}`, custom, custom},
		{"reported executable wins", `{"exe":"` + installed + `"}`, custom, installed},
		{"unavailable coreinfo", "", "", installed},
		{"unrelated PID", `{"pid":` + strconv.Itoa(os.Getpid()) + `,"exe":""}`, "", installed},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("CORE_INFO", tc.info)
			t.Setenv("MIHOMO_BIN", tc.override)
			full := Run(&store.Store{Home: t.TempDir()})
			if got := findCheck(t, full, "coreExecutable"); got.Status != "ok" || got.Message != tc.want {
				t.Fatalf("coreExecutable = %#v, want %s", got, tc.want)
			}
			for _, report := range []Report{full, RunTUNPreflight("gvisor")} {
				got := findCheck(t, report, "tunCapability")
				if got.Status != "ok" || got.Message != tc.want+" cap_net_admin,cap_net_raw=ep" {
					t.Fatalf("tunCapability = %#v, want capabilities of %s", got, tc.want)
				}
			}
		})
	}
}

func findCheck(t *testing.T, report Report, id string) Check {
	t.Helper()
	for _, check := range report.Checks {
		if check.ID == id {
			return check
		}
	}
	t.Fatalf("missing %s check", id)
	return Check{}
}

func TestTUNCapabilityUsesEffectiveProcessPermissions(t *testing.T) {
	dir := t.TempDir()
	executable := writeExecutable(t, "#!/bin/sh\n", 0o700)
	const getcap = "#!/bin/sh\n" + `printf '%s %s\n' "$1" "$FILE_CAPS"`
	if err := os.WriteFile(filepath.Join(dir, "getcap"), []byte(getcap), 0o700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir)
	const granted = "cap_net_admin,cap_net_raw=ep"
	const process = "Name:\tmihomo\nPid:\t42\nCapPrm:\t0000000000003000\nCapEff:\t"
	for _, tc := range []struct {
		name, status, fileCaps, wantStatus, wantKey string
	}{
		{"effective via service", process + "0000000000003000", "", "ok", ""},
		{"file granted after startup", process + "0000000000000000", granted, "warning", "diagnosticCapabilityRestartRequired"},
		{"only net_admin", process + "1000", "cap_net_admin=ep", "warning", "diagnosticCapabilityMissing"},
		{"only net_raw", process + "2000", "cap_net_raw=ep", "warning", "diagnosticCapabilityMissing"},
		{"permitted but ineffective", process + "0", "cap_net_admin,cap_net_raw=p", "warning", "diagnosticCapabilityMissing"},
		{"inactive core", "", granted, "ok", ""},
		{"separate capability groups", "", "cap_net_raw=eip cap_net_admin+ep", "ok", ""},
		{"additional capability group", "", "cap_kill=eip cap_net_admin,cap_net_raw+ep", "ok", ""},
		{"one ineffective group", "", "cap_net_raw=eip cap_net_admin+p", "warning", "diagnosticCapabilityMissing"},
		{"malformed status", process + "invalid", granted, "ok", ""},
		{"reused PID", "Name:\tother\nCapEff:\t3000", "", "warning", "diagnosticCapabilityMissing"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("FILE_CAPS", tc.fileCaps)
			var report Report
			addCapabilityCheck(&report, executable, tc.status)
			got := findCheck(t, report, "tunCapability")
			if got.Status != tc.wantStatus || got.MessageKey != tc.wantKey {
				t.Fatalf("tunCapability = %#v, want %s %s", got, tc.wantStatus, tc.wantKey)
			}
		})
	}

	// Only getcap is available. A duplicate attempt to use pkexec would fail.
	t.Setenv("FILE_CAPS", granted)
	if err := ensureFileTUNCapabilities(executable); err != nil {
		t.Fatalf("already granted file capabilities: %v", err)
	}
}

func TestFileIdentityDetectsReplacement(t *testing.T) {
	t.Run("unchanged", func(t *testing.T) {
		path := writeExecutable(t, "mihomo", 0o700)
		opened := openTestExecutable(t, path)
		defer opened.Close()
		if err := sameFileIdentity(path, opened); err != nil {
			t.Fatal(err)
		}
	})

	t.Run("recreate", func(t *testing.T) {
		path := writeExecutable(t, "mihomo", 0o700)
		opened := openTestExecutable(t, path)
		defer opened.Close()
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("replaced"), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := sameFileIdentity(path, opened); err == nil {
			t.Fatal("expected a deleted and recreated executable to fail the identity check")
		}
	})

	t.Run("rename", func(t *testing.T) {
		dir := t.TempDir()
		path := filepath.Join(dir, "mihomo")
		if err := os.WriteFile(path, []byte("mihomo"), 0o700); err != nil {
			t.Fatal(err)
		}
		opened := openTestExecutable(t, path)
		defer opened.Close()
		replacement := filepath.Join(dir, "replacement")
		if err := os.WriteFile(replacement, []byte("other"), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(replacement, path); err != nil {
			t.Fatal(err)
		}
		if err := sameFileIdentity(path, opened); err == nil {
			t.Fatal("expected an atomic rename replacement to fail the identity check")
		}
	})

	t.Run("nonexecutable", func(t *testing.T) {
		path := writeExecutable(t, "data", 0o600)
		if _, err := openExecutable(path); err == nil {
			t.Fatal("expected a non-executable file to be rejected")
		}
		executable := writeExecutable(t, "mihomo", 0o700)
		opened := openTestExecutable(t, executable)
		defer opened.Close()
		if err := os.Chmod(executable, 0o600); err != nil {
			t.Fatal(err)
		}
		if err := sameFileIdentity(executable, opened); err == nil {
			t.Fatal("expected a file that lost its execute bit to be rejected")
		}
	})
}

func writeExecutable(t *testing.T, contents string, mode os.FileMode) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "mihomo")
	if err := os.WriteFile(path, []byte(contents), mode); err != nil {
		t.Fatal(err)
	}
	// WriteFile applies the process umask. The identity checks need the exact mode.
	if err := os.Chmod(path, mode); err != nil {
		t.Fatal(err)
	}
	return path
}

func openTestExecutable(t *testing.T, path string) *os.File {
	t.Helper()
	opened, err := openExecutable(path)
	if err != nil {
		t.Fatal(err)
	}
	return opened
}

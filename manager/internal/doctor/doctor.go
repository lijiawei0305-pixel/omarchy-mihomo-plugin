package doctor

import (
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/lijiawei0305-pixel/omarchy-mihomo-plugin/manager/internal/config"
	"github.com/lijiawei0305-pixel/omarchy-mihomo-plugin/manager/internal/core"
	"github.com/lijiawei0305-pixel/omarchy-mihomo-plugin/manager/internal/profile"
	"github.com/lijiawei0305-pixel/omarchy-mihomo-plugin/manager/internal/store"
	"github.com/lijiawei0305-pixel/omarchy-mihomo-plugin/manager/internal/validator"
)

type Check struct {
	ID          string   `json:"id"`
	Status      string   `json:"status"`
	Message     string   `json:"message"`
	MessageKey  string   `json:"messageKey,omitempty"`
	MessageArgs []string `json:"messageArgs,omitempty"`
}

type Report struct {
	Checks []Check `json:"checks"`
}

type RepairResult struct {
	Executable string `json:"executable"`
	Restarted  bool   `json:"restarted"`
	Preflight  Report `json:"preflight"`
}

// RunTUNPreflight checks the host-side prerequisites that can be evaluated
// before a candidate enables TUN. Unlike Run, it does not need a readable
// runtime config or an active profile; the UI uses it immediately before an
// explicit TUN enable action.
func RunTUNPreflight(stack string) Report {
	info, _ := core.CoreInfo()
	r := Report{}
	addCapabilityCheck(&r, info.Executable(), processStatus(info.PID))
	addFirewallTUNPreflightCheck(&r, stack)
	return r
}

// FixTUNPermission grants only the two capabilities Mihomo needs for TUN,
// using the actual executable of the running process. It deliberately does
// not run a shell as root and never runs during setup; callers invoke it only
// after the user explicitly asks to enable TUN.
func FixTUNPermission() (RepairResult, error) {
	info, err := core.CoreInfo()
	if err != nil {
		return RepairResult{}, fmt.Errorf("cannot inspect the running Mihomo process: %w", err)
	}
	status := processStatus(info.PID)
	if !mihomoProcess(status) {
		return RepairResult{}, fmt.Errorf("cannot verify the running Mihomo process for PID %d", info.PID)
	}
	if ready, _ := effectiveTUNCapabilities(status); ready {
		result := RepairResult{Executable: info.Executable()}
		addCapabilityCheck(&result.Preflight, result.Executable, status)
		addFirewallTUNPreflightCheck(&result.Preflight, "")
		return result, nil
	}
	executable, err := runningExecutable(info)
	if err != nil {
		return RepairResult{}, err
	}
	if err := ensureFileTUNCapabilities(executable); err != nil {
		return RepairResult{}, err
	}

	restarted, err := restartManagedService()
	if err != nil {
		return RepairResult{Executable: executable}, err
	}
	if !restarted {
		return RepairResult{Executable: executable}, fmt.Errorf(
			"capabilities were granted to %s; restart Mihomo before enabling TUN", executable)
	}
	if err := waitForController(); err != nil {
		return RepairResult{Executable: executable, Restarted: true}, err
	}
	report := RunTUNPreflight("")
	if !capabilityCheckOK(report) {
		return RepairResult{Executable: executable, Restarted: true, Preflight: report},
			fmt.Errorf("TUN capability verification failed after restarting Mihomo")
	}
	return RepairResult{Executable: executable, Restarted: true, Preflight: report}, nil
}

func ensureFileTUNCapabilities(executable string) error {
	caps, err := fileTUNCapabilities(executable)
	if err != nil || caps != "" {
		return err
	}
	pkexec, err := privilegedTool("pkexec")
	if err != nil {
		return err
	}
	setcap, err := privilegedTool("setcap")
	if err != nil {
		return err
	}
	// Keep the original inode open until the check below. Remembering only the
	// device and inode numbers is not enough: once that file is closed, a new
	// file created at the same path can be given the same inode number.
	// setcap still updates the path, not this descriptor. A file that receives
	// the capability and is then renamed away before the check is not covered.
	opened, err := openExecutable(executable)
	if err != nil {
		return err
	}
	defer opened.Close()
	cmd := exec.Command(pkexec, setcap, "cap_net_admin,cap_net_raw=+ep", executable)
	if output, runErr := cmd.CombinedOutput(); runErr != nil {
		message := strings.TrimSpace(string(output))
		if message == "" {
			message = runErr.Error()
		}
		return fmt.Errorf("could not grant TUN capabilities: %s", message)
	}
	if err := sameFileIdentity(executable, opened); err != nil {
		cleanup, _ := exec.Command(pkexec, setcap, "-r", executable).CombinedOutput()
		detail := strings.TrimSpace(string(cleanup))
		if detail != "" {
			return fmt.Errorf("Mihomo executable changed while granting TUN capabilities: %w (%s)", err, detail)
		}
		return fmt.Errorf("Mihomo executable changed while granting TUN capabilities: %w", err)
	}
	caps, err = fileTUNCapabilities(executable)
	if err != nil {
		return err
	}
	if caps == "" {
		return fmt.Errorf("Mihomo capabilities could not be verified for %s", executable)
	}
	return nil
}

func runningExecutable(info core.Info) (string, error) {
	if info.PID <= 0 {
		return "", fmt.Errorf("Mihomo process ID is unavailable; cannot safely repair TUN permissions")
	}
	path, err := filepath.EvalSymlinks(fmt.Sprintf("/proc/%d/exe", info.PID))
	if err != nil {
		return "", fmt.Errorf("cannot resolve Mihomo executable for PID %d: %w", info.PID, err)
	}
	stat, err := os.Stat(path)
	if err != nil || !stat.Mode().IsRegular() || stat.Mode()&0111 == 0 {
		return "", fmt.Errorf("Mihomo executable is not a regular executable: %s", path)
	}
	return path, nil
}

func openExecutable(path string) (*os.File, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("cannot inspect Mihomo executable: %w", err)
	}
	if err := requireExecutableStat(file); err != nil {
		file.Close()
		return nil, err
	}
	return file, nil
}

func sameFileIdentity(path string, opened *os.File) error {
	held, err := opened.Stat()
	if err != nil {
		return fmt.Errorf("cannot inspect Mihomo executable: %w", err)
	}
	current, err := os.Stat(path)
	if err != nil {
		return fmt.Errorf("cannot inspect Mihomo executable: %w", err)
	}
	if err := requireExecutableInfo(current); err != nil {
		return err
	}
	if !os.SameFile(held, current) {
		return fmt.Errorf("executable inode changed")
	}
	return nil
}

func requireExecutableStat(file *os.File) error {
	info, err := file.Stat()
	if err != nil {
		return fmt.Errorf("cannot inspect Mihomo executable: %w", err)
	}
	return requireExecutableInfo(info)
}

func requireExecutableInfo(info os.FileInfo) error {
	if info == nil || !info.Mode().IsRegular() || info.Mode()&0o111 == 0 {
		return fmt.Errorf("Mihomo executable is not a regular executable")
	}
	return nil
}

func privilegedTool(name string) (string, error) {
	path, err := exec.LookPath(name)
	if err != nil {
		return "", fmt.Errorf("%s is unavailable", name)
	}
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		return "", fmt.Errorf("cannot resolve %s: %w", name, err)
	}
	stat, err := os.Stat(resolved)
	if err != nil || !stat.Mode().IsRegular() || stat.Mode()&0111 == 0 {
		return "", fmt.Errorf("%s is not an executable file", name)
	}
	return resolved, nil
}

// A running core may inherit capabilities from systemd even when getcap
// reports none. Conversely, a file grant takes effect only on the next exec.
func processStatus(pid int) string {
	if pid <= 0 {
		return ""
	}
	status, err := os.ReadFile(fmt.Sprintf("/proc/%d/status", pid))
	if err != nil {
		return ""
	}
	return string(status)
}

func statusField(status, key string) string {
	for _, line := range strings.Split(status, "\n") {
		if value, ok := strings.CutPrefix(line, key+":"); ok {
			return strings.TrimSpace(value)
		}
	}
	return ""
}

func mihomoProcess(status string) bool {
	// Match mihomo-ctl's core_pid and ignore a PID reused by another program.
	switch statusField(status, "Name") {
	case "mihomo", "mihomo-alpha", "verge-mihomo", "clash-meta", "clash":
		return true
	}
	return false
}

func effectiveTUNCapabilities(status string) (ready, known bool) {
	if !mihomoProcess(status) {
		return false, false
	}
	bits, err := strconv.ParseUint(statusField(status, "CapEff"), 16, 64)
	if err != nil {
		return false, false
	}
	const required = 1<<12 | 1<<13 // Linux CAP_NET_ADMIN and CAP_NET_RAW
	return bits&required == required, true
}

func fileTUNCapabilities(executable string) (string, error) {
	getcap, err := privilegedTool("getcap")
	if err != nil {
		return "", err
	}
	path, err := filepath.EvalSymlinks(executable)
	if err != nil {
		return "", err
	}
	output, err := exec.Command(getcap, path).Output()
	if err != nil {
		return "", fmt.Errorf("cannot read Mihomo file capabilities: %w", err)
	}
	report := strings.TrimSpace(string(output))
	capabilities, _ := strings.CutPrefix(report, path+" ")
	var admin, raw bool
	for _, group := range strings.Fields(capabilities) {
		separator := strings.IndexAny(group, "=+")
		if separator < 0 {
			continue
		}
		names, flags := group[:separator], group[separator+1:]
		if !strings.Contains(flags, "e") || !strings.Contains(flags, "p") {
			continue
		}
		for _, name := range strings.Split(names, ",") {
			admin = admin || name == "cap_net_admin"
			raw = raw || name == "cap_net_raw"
		}
	}
	if admin && raw {
		return report, nil
	}
	return "", nil
}

func restartManagedService() (bool, error) {
	configHome := os.Getenv("XDG_CONFIG_HOME")
	if configHome == "" {
		configHome = filepath.Join(os.Getenv("HOME"), ".config")
	}
	serviceDir := os.Getenv("OMARCHY_MIHOMO_SYSTEMD_USER_DIR")
	if serviceDir == "" {
		serviceDir = filepath.Join(configHome, "systemd", "user")
	}
	servicePath := filepath.Join(serviceDir, "omarchy-mihomo.service")
	service, err := os.ReadFile(servicePath)
	if os.IsNotExist(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if !strings.Contains(string(service), "X-Omarchy-Mihomo-Managed: true") {
		return false, nil
	}
	systemctl, err := privilegedTool("systemctl")
	if err != nil {
		return false, err
	}
	output, err := exec.Command(systemctl, "--user", "try-restart", "omarchy-mihomo.service").CombinedOutput()
	if err != nil {
		message := strings.TrimSpace(string(output))
		if message == "" {
			message = err.Error()
		}
		return false, fmt.Errorf("could not restart the managed Mihomo service: %s", message)
	}
	return true, nil
}

func waitForController() error {
	attempts := 24
	if raw := os.Getenv("OMARCHY_MIHOMO_TUN_RESTART_ATTEMPTS"); raw != "" {
		if value, err := strconv.Atoi(raw); err == nil && value > 0 {
			attempts = value
		}
	}
	for i := 0; i < attempts; i++ {
		if _, err := core.Run("get", "/version"); err == nil {
			return nil
		}
		time.Sleep(250 * time.Millisecond)
	}
	return fmt.Errorf("Mihomo controller did not recover after restarting the managed service")
}

func capabilityCheckOK(report Report) bool {
	for _, check := range report.Checks {
		if check.ID == "tunCapability" {
			return check.Status == "ok"
		}
	}
	return false
}

// appendCheck keeps the human-readable CLI message while also carrying a
// stable translation key for the QML diagnostics page. Dynamic values remain
// in MessageArgs so the UI can translate the surrounding sentence.
func appendCheck(r *Report, id, status, message string, localization ...string) {
	check := Check{ID: id, Status: status, Message: message}
	if len(localization) > 0 {
		check.MessageKey = localization[0]
		if len(localization) > 1 {
			check.MessageArgs = append([]string(nil), localization[1:]...)
		}
	}
	r.Checks = append(r.Checks, check)
}

func Run(s *store.Store) Report {
	r := Report{}
	add := func(id, status, message string, localization ...string) {
		appendCheck(&r, id, status, message, localization...)
	}

	idx, indexErr := profile.LoadIndex(s)
	if indexErr != nil {
		add("activeProfile", "error", "profile index could not be read", "diagnosticProfileIndexUnreadable")
	} else if idx.ActiveProfile == "" {
		add("activeProfile", "warning", "no profile is active", "diagnosticNoProfile")
	} else if meta, err := profile.LoadMeta(s, idx.ActiveProfile); err != nil {
		add("activeProfile", "error", "active profile metadata could not be read", "diagnosticProfileMetadataUnreadable")
	} else {
		add("activeProfile", "ok", meta.Name)
	}

	info, err := core.CoreInfo()
	executable := info.Executable()
	if executable == "" {
		add("coreExecutable", "warning", "mihomo executable was not reported", "diagnosticExecutableUnreported")
	} else if stat, statErr := os.Stat(executable); statErr != nil || requireExecutableInfo(stat) != nil {
		add("coreExecutable", "error", "mihomo executable is not available", "diagnosticExecutableUnavailable")
	} else {
		add("coreExecutable", "ok", executable)
	}
	if err != nil {
		add("process", "warning", "mihomo process information is unavailable", "diagnosticProcessUnavailable")
		add("version", "warning", "mihomo version could not be queried", "diagnosticVersionUnavailable")
		add("controller", "error", "mihomo controller is unavailable", "diagnosticControllerUnavailable")
		add("currentConfig", "warning", "running config path is unavailable", "diagnosticConfigPathUnavailable")
		add("configApi", "error", "running config could not be queried", "diagnosticConfigUnavailable")
		addNetworkChecksWithRuntime(&r, map[string]any{}, runtimeConfig(s))
		addRuntimeChecks(&r, s, false)
		addCapabilityCheck(&r, executable, "")
		addResolverChecks(&r)
		addDNSQueryCheck(&r)
		addProxyConnectivityCheck(&r, map[string]any{})
		return r
	}

	if info.PID > 0 {
		if _, statErr := os.Stat(fmt.Sprintf("/proc/%d", info.PID)); statErr == nil {
			add("process", "ok", fmt.Sprintf("PID %d", info.PID), "diagnosticProcessPID", strconv.Itoa(info.PID))
		} else {
			add("process", "warning", fmt.Sprintf("reported PID %d is not present", info.PID), "diagnosticProcessMissing", strconv.Itoa(info.PID))
		}
	} else {
		add("process", "warning", "mihomo process ID was not reported", "diagnosticProcessIDUnreported")
	}

	if info.ControllerTarget != "" {
		add("controller", "ok", info.ControllerTarget)
	} else {
		add("controller", "warning", "controller target was not reported", "diagnosticControllerTargetUnreported")
	}

	if info.ConfigPath != "" {
		if stat, statErr := os.Stat(info.ConfigPath); statErr == nil && stat.Mode().IsRegular() {
			add("currentConfig", "ok", info.ConfigPath)
		} else {
			add("currentConfig", "error", "running config file is not available", "diagnosticConfigFileUnavailable")
		}
	} else {
		add("currentConfig", "warning", "running config path unavailable", "diagnosticConfigPathUnavailable")
	}

	if version, versionErr := coreObject("/version"); versionErr != nil {
		add("version", "warning", "mihomo version could not be queried", "diagnosticVersionUnavailable")
	} else if value := firstString(version, "version", "meta.version"); value != "" {
		add("version", "ok", value)
	} else {
		add("version", "warning", "mihomo returned no version", "diagnosticVersionEmpty")
	}

	configs, configErr := coreObject("/configs")
	if configErr != nil {
		add("configApi", "error", "running config could not be queried", "diagnosticConfigUnavailable")
		addNetworkChecksWithRuntime(&r, map[string]any{}, runtimeConfig(s))
	} else {
		add("configApi", "ok", "running config is readable", "diagnosticConfigReadable")
		addNetworkChecksWithRuntime(&r, configs, runtimeConfig(s))
		addSystemProxyCheck(&r, configs)
	}

	addRuntimeChecks(&r, s, configErr == nil)
	addCapabilityCheck(&r, executable, processStatus(info.PID))
	addResolverChecks(&r)
	addDNSQueryCheck(&r)
	if configErr == nil {
		addProxyConnectivityCheck(&r, configs)
	} else {
		addProxyConnectivityCheck(&r, map[string]any{})
	}
	return r
}

func coreObject(path string) (map[string]any, error) {
	b, err := core.Run("get", path)
	if err != nil {
		return nil, err
	}
	var out map[string]any
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func firstString(data map[string]any, keys ...string) string {
	for _, key := range keys {
		value := anyAt(data, key)
		if text, ok := value.(string); ok && strings.TrimSpace(text) != "" {
			return text
		}
	}
	return ""
}

func anyAt(data map[string]any, dotted string) any {
	var current any = data
	for _, part := range strings.Split(dotted, ".") {
		object, ok := current.(map[string]any)
		if !ok {
			return nil
		}
		current, ok = object[part]
		if !ok {
			return nil
		}
	}
	return current
}

func boolAt(data map[string]any, key string) (bool, bool) {
	value := anyAt(data, key)
	result, ok := value.(bool)
	return result, ok
}

func intAt(data map[string]any, key string) int {
	value := anyAt(data, key)
	switch number := value.(type) {
	case float64:
		return int(number)
	case json.Number:
		parsed, _ := number.Int64()
		return int(parsed)
	case int:
		return number
	case string:
		parsed, _ := strconv.Atoi(number)
		return parsed
	default:
		return 0
	}
}

func objectAt(data map[string]any, key string) map[string]any {
	value, _ := anyAt(data, key).(map[string]any)
	return value
}

func addNetworkChecks(r *Report, configs map[string]any) {
	addNetworkChecksWithRuntime(r, configs, nil)
}

func runtimeConfig(s *store.Store) map[string]any {
	if s == nil {
		return nil
	}
	b, err := os.ReadFile(s.CurrentPath())
	if err != nil {
		return nil
	}
	parsed, err := config.Parse(b)
	if err != nil {
		return nil
	}
	return parsed
}

func addNetworkChecksWithRuntime(r *Report, configs, runtime map[string]any) {
	tun := objectAt(configs, "tun")
	enabled, reported := boolAt(tun, "enable")
	if reported {
		if enabled {
			appendCheck(r, "tunEnabled", "ok", "enabled", "enabled")
		} else {
			appendCheck(r, "tunEnabled", "info", "disabled", "disabled")
		}
	} else {
		appendCheck(r, "tunEnabled", "warning", "TUN setting was not reported", "diagnosticSettingUnreported", "TUN")
	}
	if !reported || enabled {
		if stack := firstString(tun, "stack"); stack != "" {
			appendCheck(r, "tunStack", "ok", stack)
		} else {
			appendCheck(r, "tunStack", "warning", "TUN stack was not reported", "diagnosticFieldUnreported", "TUN stack")
		}
		if device := firstString(tun, "device"); device != "" {
			if _, err := exec.LookPath("ip"); err != nil {
				appendCheck(r, "tunInterface", "warning", "ip command is unavailable", "diagnosticIPUnavailable")
			} else if err := exec.Command("ip", "link", "show", device).Run(); err != nil {
				appendCheck(r, "tunInterface", "warning", device+" is not present", "diagnosticInterfaceMissing", device)
			} else {
				appendCheck(r, "tunInterface", "ok", device)
			}
		} else {
			appendCheck(r, "tunInterface", "warning", "TUN interface was not reported", "diagnosticFieldUnreported", "TUN interface")
		}
	}

	dns := objectAt(configs, "dns")
	runtimeDNS := objectAt(runtime, "dns")
	dnsEnabled, dnsReported := boolAt(dns, "enable")
	if !dnsReported {
		dnsEnabled, dnsReported = boolAt(runtimeDNS, "enable")
	}
	if dnsReported {
		status := "warning"
		message := "disabled"
		if dnsEnabled {
			status, message = "ok", "enabled"
		}
		if dnsEnabled {
			appendCheck(r, "dnsEnabled", status, message, "enabled")
		} else {
			appendCheck(r, "dnsEnabled", status, message, "disabled")
		}
	} else {
		appendCheck(r, "dnsEnabled", "warning", "DNS setting was not reported", "diagnosticSettingUnreported", "DNS")
	}
	mode := firstString(dns, "enhanced-mode")
	if mode == "" {
		mode = firstString(runtimeDNS, "enhanced-mode")
	}
	if mode != "" {
		appendCheck(r, "dnsMode", "ok", mode)
	} else {
		appendCheck(r, "dnsMode", "warning", "DNS mode was not reported", "diagnosticFieldUnreported", "DNS mode")
	}

	port := core.HTTPProxyPort(configs)
	if port > 0 {
		appendCheck(r, "httpProxyPort", "ok", strconv.Itoa(port))
	} else {
		appendCheck(r, "httpProxyPort", "warning", "no proxy port is enabled", "diagnosticNoProxyPort")
	}
}

func addSystemProxyCheck(r *Report, configs map[string]any) {
	output, err := core.Run("sysproxy", "status")
	if err != nil {
		return
	}
	var status struct {
		Enabled bool   `json:"enabled"`
		Host    string `json:"host"`
		Port    int    `json:"port"`
	}
	if err := json.Unmarshal(output, &status); err != nil || !status.Enabled {
		return
	}
	mixed := core.MixedPortFromConfig(configs)
	if mixed <= 0 {
		appendCheck(r, "systemProxy", "error", "system proxy is enabled but mixed-port is unavailable", "diagnosticSystemProxyNoMixedPort")
		return
	}
	if status.Port != mixed {
		appendCheck(r, "systemProxy", "error",
			fmt.Sprintf("system proxy points to port %d, but mixed-port is %d", status.Port, mixed),
			"diagnosticSystemProxyPortMismatch", strconv.Itoa(status.Port), strconv.Itoa(mixed))
		return
	}
	host := "127.0.0.1"
	switch status.Host {
	case "localhost":
		host = status.Host
	case "::1", "[::1]":
		host = "::1"
	}
	endpoint := net.JoinHostPort(host, strconv.Itoa(mixed))
	conn, err := net.DialTimeout("tcp", endpoint, time.Second)
	if err != nil {
		appendCheck(r, "systemProxy", "error",
			fmt.Sprintf("Mihomo is not listening at the system proxy address %s", endpoint),
			"diagnosticSystemProxyListenerMissing", endpoint)
		return
	}
	_ = conn.Close()
	appendCheck(r, "systemProxy", "ok", endpoint, "diagnosticSystemProxyHealthy", endpoint)
}

func addRuntimeChecks(r *Report, s *store.Store, controllerReadable bool) {
	if stat, err := os.Stat(s.CurrentPath()); err == nil && stat.Mode().IsRegular() {
		appendCheck(r, "runtime", "ok", s.CurrentPath())
		if controllerReadable {
			if err := validator.Validate(core.Binary(), s.CurrentPath()); err != nil {
				appendCheck(r, "validation", "error", err.Error())
			} else {
				appendCheck(r, "validation", "ok", "runtime config is valid", "diagnosticRuntimeValid")
			}
		} else {
			appendCheck(r, "validation", "warning", "controller is unavailable; validation was skipped", "diagnosticValidationSkipped")
		}
	} else {
		appendCheck(r, "runtime", "warning", "managed runtime has not been created", "diagnosticRuntimeMissing")
	}
}

func addCapabilityCheck(r *Report, executable, status string) {
	ready, known := effectiveTUNCapabilities(status)
	if ready {
		appendCheck(r, "tunCapability", "ok", "PID "+statusField(status, "Pid")+" cap_net_admin,cap_net_raw=ep")
		return
	}
	if stat, err := os.Stat(executable); err != nil || requireExecutableInfo(stat) != nil {
		appendCheck(r, "tunCapability", "warning", "mihomo executable is unavailable", "diagnosticExecutableUnavailable")
		return
	}
	caps, err := fileTUNCapabilities(executable)
	if err != nil {
		appendCheck(r, "tunCapability", "warning", "getcap is unavailable", "diagnosticGetcapUnavailable")
		return
	}
	if caps != "" {
		if known {
			appendCheck(r, "tunCapability", "warning", "Mihomo has TUN file permissions. Restart Mihomo to apply them.", "diagnosticCapabilityRestartRequired")
		} else {
			appendCheck(r, "tunCapability", "ok", caps)
		}
		return
	}
	appendCheck(r, "tunCapability", "warning",
		"mihomo is missing cap_net_admin or cap_net_raw; run doctor fix-tun-permission",
		"diagnosticCapabilityMissing")
}

func addResolverChecks(r *Report) {
	if err := exec.Command("systemctl", "is-active", "--quiet", "systemd-resolved").Run(); err == nil {
		appendCheck(r, "systemdResolved", "ok", "systemd-resolved is active", "diagnosticResolvedActive")
	} else {
		appendCheck(r, "systemdResolved", "warning", "systemd-resolved is not active", "diagnosticResolvedInactive")
	}
	if target, err := os.Readlink("/etc/resolv.conf"); err == nil {
		appendCheck(r, "resolvConf", "ok", target)
	} else {
		appendCheck(r, "resolvConf", "warning", "/etc/resolv.conf could not be inspected", "diagnosticResolvConfUnavailable")
	}
	if _, err := exec.LookPath("resolvectl"); err == nil {
		appendCheck(r, "resolvectl", "ok", "resolvectl is available", "diagnosticResolvectlAvailable")
	} else {
		appendCheck(r, "resolvectl", "warning", "resolvectl is unavailable", "diagnosticResolvectlUnavailable")
	}
}

func addDNSQueryCheck(r *Report) {
	path := "/dns/query?name=" + url.QueryEscape("example.com") + "&type=A"
	if _, err := core.Run("get", path); err == nil {
		appendCheck(r, "dnsQuery", "ok", "example.com resolved through the core", "diagnosticDNSQuerySucceeded")
	} else {
		appendCheck(r, "dnsQuery", "warning", "DNS query through the core failed", "diagnosticDNSQueryFailed")
	}
}

func addProxyConnectivityCheck(r *Report, configs map[string]any) {
	port := core.HTTPProxyPort(configs)
	if port <= 0 {
		appendCheck(r, "proxyConnectivity", "warning", "no HTTP-capable proxy port is enabled", "diagnosticNoHTTPProxyPort")
		return
	}
	curl, err := exec.LookPath("curl")
	if err != nil {
		appendCheck(r, "proxyConnectivity", "warning", "curl is unavailable", "diagnosticCurlUnavailable")
		return
	}
	proxy := "http://127.0.0.1:" + strconv.Itoa(port)
	cmd := exec.Command(curl, "--fail", "--silent", "--show-error", "--max-time", "8", "--connect-timeout", "5", "--proxy", proxy, "--head", "https://www.gstatic.com/generate_204")
	if err := cmd.Run(); err != nil {
		appendCheck(r, "proxyConnectivity", "warning", "proxy connectivity check failed", "diagnosticProxyCheckFailed")
		addFirewallTUNCompatibilityCheck(r, configs)
		return
	}
	appendCheck(r, "proxyConnectivity", "ok", "proxy request succeeded", "diagnosticProxyCheckSucceeded")
}

func addFirewallTUNCompatibilityCheck(r *Report, configs map[string]any) {
	stack, ok := firewallSensitiveTUNStack(configs)
	if !ok {
		return
	}
	firewall, active := activeFirewall()
	if !active {
		return
	}
	appendCheck(r, "firewallTunCompatibility", "warning",
		fmt.Sprintf("%s TUN stack may conflict with %s; try mips or gVisor, or adjust firewall rules", stack, firewall),
		"diagnosticFirewallTunCompatibility", stack, firewall)
}

func addFirewallTUNPreflightCheck(r *Report, stack string) {
	stack = strings.ToLower(strings.TrimSpace(stack))
	if stack == "" {
		stack = profile.DefaultTUNStack
	}
	if stack != "system" && stack != "mixed" {
		appendCheck(r, "firewallTunCompatibility", "ok", stack)
		return
	}
	firewall, active := activeFirewall()
	if active {
		appendCheck(r, "firewallTunCompatibility", "warning",
			fmt.Sprintf("%s TUN stack may conflict with %s; try mips or gVisor, or adjust firewall rules", stack, firewall),
			"diagnosticFirewallTunCompatibility", stack, firewall)
		return
	}
	appendCheck(r, "firewallTunCompatibility", "ok", stack)
}

func firewallSensitiveTUNStack(configs map[string]any) (string, bool) {
	tun := objectAt(configs, "tun")
	enabled, ok := boolAt(tun, "enable")
	if !ok || !enabled {
		return "", false
	}
	stack := strings.ToLower(strings.TrimSpace(firstString(tun, "stack")))
	if stack != "system" && stack != "mixed" {
		return "", false
	}
	return stack, true
}

func activeFirewall() (string, bool) {
	if ufw, err := exec.LookPath("ufw"); err == nil {
		if output, runErr := exec.Command(ufw, "status").CombinedOutput(); runErr == nil && strings.Contains(strings.ToLower(string(output)), "status: active") {
			return "UFW", true
		}
	}
	if firewallCmd, err := exec.LookPath("firewall-cmd"); err == nil {
		if output, runErr := exec.Command(firewallCmd, "--state").CombinedOutput(); runErr == nil && strings.EqualFold(strings.TrimSpace(string(output)), "running") {
			return "firewalld", true
		}
	}
	return "", false
}

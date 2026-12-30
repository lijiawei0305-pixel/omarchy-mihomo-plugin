package config

// RuntimeDNS is the subset of a compiled or running YAML document that the
// Config page shows in the core overview.
type RuntimeDNS struct {
	Enable bool
	Listen string
	Mode   string
	FakeIP string
}

func RuntimeDNSFrom(doc map[string]any) RuntimeDNS {
	dns, _ := doc["dns"].(map[string]any)
	return RuntimeDNS{
		Enable: boolValue(dns["enable"]),
		Listen: stringValue(dns["listen"]),
		Mode:   stringValue(dns["enhanced-mode"]),
		FakeIP: stringValue(dns["fake-ip-range"]),
	}
}

func boolValue(value any) bool {
	flag, _ := value.(bool)
	return flag
}

func stringValue(value any) string {
	text, _ := value.(string)
	return text
}

package config

import "testing"

func TestRuntimeDNSFromCompiledDocument(t *testing.T) {
	doc, err := Parse([]byte(`
dns:
  enable: true
  listen: 127.0.0.1:1053
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
`))
	if err != nil {
		t.Fatal(err)
	}
	got := RuntimeDNSFrom(doc)
	if !got.Enable || got.Listen != "127.0.0.1:1053" || got.Mode != "fake-ip" || got.FakeIP != "198.18.0.1/16" {
		t.Fatalf("RuntimeDNSFrom = %#v", got)
	}
}

func TestRuntimeDNSFromMissingSection(t *testing.T) {
	got := RuntimeDNSFrom(map[string]any{"mode": "rule"})
	if got.Enable || got.Listen != "" || got.Mode != "" || got.FakeIP != "" {
		t.Fatalf("missing DNS = %#v", got)
	}
}

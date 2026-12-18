package jsonout

import (
	"bytes"
	"testing"
)

func TestEncodeSortedUnescaped(t *testing.T) {
	var output bytes.Buffer
	document := map[string]any{"z": []string{"🐈", "<&>"}, "a": true}
	if err := Encode(&output, document); err != nil {
		t.Fatal(err)
	}
	want := []byte("{\"a\":true,\"z\":[\"🐈\",\"<&>\"]}\n")
	if !bytes.Equal(output.Bytes(), want) {
		t.Fatalf("encoding: %s", output.Bytes())
	}
	output.Reset()
	if err := Encode(&output, document); err != nil || !bytes.Equal(output.Bytes(), want) {
		t.Fatalf("repeat encoding: %s (%v)", output.Bytes(), err)
	}
}

// Package ojson reads a JSON object keeping its key order. Reports iterate scripts/image-policy.json
// in file order (stacks, companions, omitted services), as the Python checks did; a Go map would
// shuffle them on every run.
package ojson

import (
	"bytes"
	"encoding/json"
	"fmt"
)

// Object is a JSON object: its keys in file order, and each value still encoded.
type Object struct {
	Keys []string
	Vals map[string]json.RawMessage
}

func (o *Object) UnmarshalJSON(data []byte) error {
	dec := json.NewDecoder(bytes.NewReader(data))
	t, err := dec.Token()
	if err != nil {
		return err
	}
	if d, ok := t.(json.Delim); !ok || d != '{' {
		return fmt.Errorf("ojson: want an object, got %v", t)
	}
	o.Keys, o.Vals = nil, map[string]json.RawMessage{}
	for dec.More() {
		t, err := dec.Token()
		if err != nil {
			return err
		}
		k := t.(string)
		var v json.RawMessage
		if err := dec.Decode(&v); err != nil {
			return err
		}
		if _, dup := o.Vals[k]; !dup {
			o.Keys = append(o.Keys, k)
		}
		o.Vals[k] = v
	}
	_, err = dec.Token()
	return err
}

// Has reports whether key is present.
func (o *Object) Has(key string) bool { _, ok := o.Vals[key]; return ok }

// Get decodes the value at key into v; a missing key leaves v alone and returns false.
func (o *Object) Get(key string, v any) (bool, error) {
	raw, ok := o.Vals[key]
	if !ok {
		return false, nil
	}
	return true, json.Unmarshal(raw, v)
}

// MustGet is Get for config files whose shape a person checked: a bad shape is a fatal error.
func (o *Object) MustGet(key string, v any) bool {
	ok, err := o.Get(key, v)
	if err != nil {
		panic(fmt.Errorf("%q: %w", key, err))
	}
	return ok
}

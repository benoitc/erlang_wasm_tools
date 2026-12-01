// The data_transform world in Go, built by scripts/build-tinygo-fixture.sh with
// bindings that wit-bindgen-go v0.7.0 generates into internal/. It behaves as
// the Rust fixture in ../data_transform does, but for one value: Go's empty sum
// is 0.0, where Rust's is -0.0.
package main

import (
	"math"
	"sort"
	"strings"

	"example.com/transform/internal/example/data/transform"
	"go.bytecodealliance.org/cm"
)

type result = cm.Result[transform.PersonShape, transform.Person, transform.ValidationError]

func normalize(p transform.Person) result {
	name := strings.TrimSpace(p.Name)
	if name == "" {
		return cm.Err[result](transform.ValidationErrorEmptyName())
	}
	if p.Age > 150 {
		return cm.Err[result](transform.ValidationErrorTooOld(p.Age))
	}
	email := cm.None[string]()
	if e := p.Email.Some(); e != nil {
		v := strings.ToLower(strings.TrimSpace(*e))
		if !strings.Contains(v, "@") {
			return cm.Err[result](transform.ValidationErrorBadEmail(v))
		}
		email = cm.Some(v)
	}
	seen := map[string]bool{}
	tags := []string{}
	for _, t := range p.Tags.Slice() {
		t = strings.ToLower(strings.TrimSpace(t))
		if t != "" && !seen[t] {
			seen[t] = true
			tags = append(tags, t)
		}
	}
	sort.Strings(tags)
	return cm.OK[result](transform.Person{Name: name, Age: p.Age, Email: email,
		Tags: cm.ToList(tags)})
}

func area(s transform.Shape, u transform.Unit) float64 {
	var m float64
	switch {
	case s.Circle() != nil:
		r := *s.Circle()
		m = math.Pi * r * r
	case s.Rect() != nil:
		wh := *s.Rect()
		m = wh[0] * wh[1]
	}
	if u == transform.UnitImperial {
		return m * 10.763910416709722
	}
	return m
}

func summarize(values cm.List[float64]) transform.Summary {
	vs := values.Slice()
	s := transform.Summary{Count: uint32(len(vs)), Min: cm.None[float64](),
		Max: cm.None[float64]()}
	for i, v := range vs {
		s.Sum += v
		if i == 0 {
			s.Min, s.Max = cm.Some(v), cm.Some(v)
		} else {
			s.Min = cm.Some(math.Min(s.Min.Value(), v))
			s.Max = cm.Some(math.Max(s.Max.Value(), v))
		}
	}
	return s
}

func checksum(data cm.List[uint8]) uint64 {
	h := uint64(0xcbf29ce484222325)
	for _, b := range data.Slice() {
		h ^= uint64(b)
		h *= 0x00000100000001b3
	}
	return h
}

func split(input string, sep rune) cm.List[string] {
	return cm.ToList(strings.Split(input, string(sep)))
}

func swap(t cm.Tuple3[uint32, string, bool]) cm.Tuple3[bool, string, uint32] {
	return cm.Tuple3[bool, string, uint32]{F0: t.F2, F1: t.F1, F2: t.F0}
}

func init() {
	transform.Exports.Normalize = normalize
	transform.Exports.Area = area
	transform.Exports.Summarize = summarize
	transform.Exports.Checksum = checksum
	transform.Exports.Grant = func(c, e transform.Perms) transform.Perms { return c | e }
	transform.Exports.Split = split
	transform.Exports.Reinterpret = func(v int64) uint64 { return uint64(v) }
	transform.Exports.Swap = swap
}

func main() {}

package main

import (
    "bytes"
    "encoding/json/jsontext"
    json "encoding/json/v2"
    "fmt"
    "io"
    "os"
    "strconv"
    "time"
)

type Record struct { ID *uint64 `json:"id"`; Text *string `json:"text"` }
func must(err error) { if err != nil { panic(err) } }
// Stream tokens and inspect the decoder's existing nesting stack: O(n) work
// and O(depth) parser state, without building a second value tree.
// https://pkg.go.dev/encoding/json/jsontext#Decoder.StackDepth
func validate(input []byte) error {
    decoder := jsontext.NewDecoder(bytes.NewReader(input))
    complete := false
    for {
        _, err := decoder.ReadToken()
        if err == io.EOF {
            if complete { return nil }
            return fmt.Errorf("empty JSON document")
        }
        if err != nil { return err }
        if complete { return fmt.Errorf("extra JSON value") }
        if decoder.StackDepth() > 128 { return fmt.Errorf("JSON depth limit exceeded") }
        complete = decoder.StackDepth() == 0
    }
}
func decode(shape string, input []byte) any {
    must(validate(input))
    switch shape {
    case "record":
        value := new(Record)
        must(json.Unmarshal(input, value))
        if value.ID == nil || value.Text == nil { panic("missing required field") }
        return value
    case "sequence":
        value := new([]uint64); must(json.Unmarshal(input, value)); return value
    case "dynamic":
        value := new(any); must(json.Unmarshal(input, value)); return value
    default: panic("unsupported reference shape")
    }
}
func main() {
    if len(os.Args) == 2 && os.Args[1] == "policy" {
        for _, invalid := range [][]byte{[]byte(`{"a":1,"\u0061":2}`), []byte(`"\ud800"`), {'"', 0xff, '"'}, []byte(`[] true`)} {
            if validate(invalid) == nil { panic("strict JSON policy probe accepted invalid input") }
        }
        atLimit := append(bytes.Repeat([]byte{'['}, 128), '0')
        atLimit = append(atLimit, bytes.Repeat([]byte{']'}, 128)...)
        must(validate(atLimit))
        tooDeep := append([]byte{'['}, atLimit...)
        tooDeep = append(tooDeep, ']')
        if validate(tooDeep) == nil { panic("depth policy probe accepted excessive nesting") }
        fmt.Println(`{"policy_probes":"passed"}`); return
    }
    if len(os.Args) != 8 { panic("usage: jsonv2 SHAPE syntax|decode|encode cold|reused INPUT COUNT OUTPUT SAMPLE") }
    shape, operation := os.Args[1], os.Args[2]
    input, err := os.ReadFile(os.Args[4]); must(err)
    count, err := strconv.Atoi(os.Args[5]); must(err)
    if count < 1 { panic("nonpositive iteration count") }
    source := decode(shape, input)
    times := make([]int64, 0, count)
    var output []byte
    var elapsed int64
    var checksum, capacity int
    for range count {
        start := time.Now()
        switch operation {
        case "syntax":
            must(validate(input))
            duration := time.Since(start).Nanoseconds(); times = append(times, duration); elapsed += duration
            output = nil; checksum += len(input)
        case "decode":
            value := decode(shape, input)
            duration := time.Since(start).Nanoseconds(); times = append(times, duration); elapsed += duration
            output, err = json.Marshal(value, json.Deterministic(true)); must(err)
            checksum += len(output)
        case "encode":
            output, err = json.Marshal(source, json.Deterministic(true)); must(err)
            duration := time.Since(start).Nanoseconds(); times = append(times, duration); elapsed += duration
            checksum += len(output)
        default: panic("unsupported operation")
        }
        if cap(output) > capacity { capacity = cap(output) }
    }
    must(os.WriteFile(os.Args[6], output, 0644))
    record := map[string]any{"native_ns":elapsed,"iterations":count,"source_bytes":len(input),"latencies_ns":times,"checksum":checksum,
        "output_slice_observed_capacity_bytes":capacity,"requested_storage_mode":os.Args[3],
        "storage_policy":"Marshal allocates each result; internal library pools not caller-controlled; mode is not Deserialize-in-place",
        "parser_passes_per_operation":1,"payload_copy_bytes_total":nil}
    if operation == "decode" { record["parser_passes_per_operation"] = 2 }
    if operation == "encode" { record["parser_passes_per_operation"] = 0 }
    data, err := json.Marshal(record, json.Deterministic(true)); must(err); fmt.Println(string(data))
}

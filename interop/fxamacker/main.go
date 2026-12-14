package main

import (
    "encoding/hex"
    "encoding/json"
    "fmt"
    "math"
    "os"
    "path/filepath"
    "reflect"

    "github.com/fxamacker/cbor/v2"
)

// No native serializer code is linked. Go map equality is not the package's
// structural wire-key relation; classify records preserve that distinction.
type fixture struct {
    ID string `json:"id"`
    Declaration string `json:"type_declaration"`
    Value any `json:"-"`
}

func fixtures() []fixture {
    return []fixture{
        {"text-map", "map[string]uint64{\"b\":2,\"a\":1}", map[string]uint64{"b":2,"a":1}},
        {"core-order", "map[int64]uint64{-1:0,24:1}", map[int64]uint64{-1:0,24:1}},
        {"compound-key", "map[[2]uint64]uint64{{2,1}:0,{1,2}:1}", map[[2]uint64]uint64{{2,1}:0,{1,2}:1}},
        {"float-special", "[]float64{-0,+0,1.5,+Inf,NaN(payload=1)}", []float64{math.Copysign(0,-1),0,1.5,math.Inf(1),math.Float64frombits(0x7ff8000000000001)}},
        {"tag-preserve", "cbor.Tag{Number:42,Content:uint64(7)}", cbor.Tag{Number:42,Content:uint64(7)}},
        {"bytes", "[]byte{0,127,128,255}", []byte{0,127,128,255}},
    }
}

func check(dm cbor.DecMode, f fixture, data []byte) error {
    // Decode into precisely the emitted declaration, not a permissive JSON tree.
    destination := reflect.New(reflect.TypeOf(f.Value))
    if err := dm.Unmarshal(data, destination.Interface()); err != nil { return err }
    actual := destination.Elem().Interface()
    if expected, ok := f.Value.([]float64); ok {
        got := actual.([]float64)
        if len(got) != len(expected) { return fmt.Errorf("float length mismatch") }
        for i, want := range expected {
            if math.IsNaN(want) {
                if !math.IsNaN(got[i]) { return fmt.Errorf("NaN classification mismatch at %d",i) }
            } else if math.Float64bits(want) != math.Float64bits(got[i]) {
                return fmt.Errorf("float bits mismatch at %d",i)
            }
        }
    } else if !reflect.DeepEqual(actual, f.Value) { return fmt.Errorf("semantic mismatch: %#v != %#v",actual,f.Value) }
    return nil
}

func run() error {
    em, err := cbor.CoreDetEncOptions().EncMode()
    if err != nil { return err }
    dm, err := (cbor.DecOptions{DupMapKey:cbor.DupMapKeyEnforcedAPF,
        MaxNestedLevels:128, MaxArrayElements:1000000, MaxMapPairs:100000,
        MapKeyByteString:cbor.MapKeyByteStringAllowed}).DecMode()
    if err != nil { return err }
    if len(os.Args) != 3 && len(os.Args) != 4 { return fmt.Errorf("usage: oracle emit DIRECTORY | check ID FILE | classify FILE") }
    switch os.Args[1] {
    case "emit":
        if len(os.Args) != 3 { return fmt.Errorf("emit expects directory") }
        if err := os.MkdirAll(os.Args[2],0755); err != nil { return err }
        records := []map[string]any{}
        for _, f := range fixtures() {
            data, err := em.Marshal(f.Value)
            if err != nil { return err }
            if err := check(dm,f,data); err != nil { return fmt.Errorf("%s: %w",f.ID,err) }
            if err := os.WriteFile(filepath.Join(os.Args[2],f.ID+".cbor"),data,0644); err != nil { return err }
            records = append(records,map[string]any{"id":f.ID,"file":f.ID+".cbor","type_declaration":f.Declaration,"hex":hex.EncodeToString(data)})
        }
        data, err := json.MarshalIndent(records,"","  ")
        if err != nil { return err }
        return os.WriteFile(filepath.Join(os.Args[2],"index.json"),append(data,'\n'),0644)
    case "check":
        if len(os.Args) != 4 { return fmt.Errorf("check expects ID and file") }
        data, err := os.ReadFile(os.Args[3]); if err != nil { return err }
        for _, f := range fixtures() { if f.ID == os.Args[2] { return check(dm,f,data) } }
        return fmt.Errorf("unknown fixture %q",os.Args[2])
    case "classify":
        if len(os.Args) != 3 { return fmt.Errorf("classify expects file") }
        data, err := os.ReadFile(os.Args[2]); if err != nil { return err }
        record := map[string]any{"wellformed":true,"typed_generic":"accepted"}
        if err := dm.Wellformed(data); err != nil { record["wellformed"]=false; record["wellformed_error"]=fmt.Sprintf("%T: %v",err,err) }
        var value any
        if err := dm.Unmarshal(data,&value); err != nil {
            record["typed_generic"]="rejected"; record["typed_generic_error"]=fmt.Sprintf("%T: %v",err,err)
        } else {
            record["go_type"]=fmt.Sprintf("%T",value)
            normalized, err := em.Marshal(value)
            if err != nil {
                record["core_deterministic"]="rejected"
                record["core_deterministic_error"]=fmt.Sprintf("%T: %v",err,err)
            } else {
                record["core_deterministic"]="emitted"
                record["normalized_hex"]=hex.EncodeToString(normalized)
            }
        }
        return json.NewEncoder(os.Stdout).Encode(record)
    default:
        return fmt.Errorf("unknown operation %q",os.Args[1])
    }
}

func main() { if err := run(); err != nil { fmt.Fprintln(os.Stderr,err); os.Exit(1) } }

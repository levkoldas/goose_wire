namespace goose_wire_tokens;
import std;
import model;
import error;
import workspace;
import tape;

// Compares model events, never a guessed projection of parsed wire values.
// Preorder shape plus verified subtree counts avoids recursive host calls.
fn equal(left: goose_wire_tape::ValueRef, right: goose_wire_tape::ValueRef,
         ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_tape::valid(left) || !goose_wire_tape::valid(right) ||
       left.owner.domain != goose_wire_model::Domain.Model || right.owner.domain != goose_wire_model::Domain.Model {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "token tests require valid ModelTape views");
    }
    let left_end = left.owner.tokens[left.index].next;
    let right_end = right.owner.tokens[right.index].next;
    if left_end - left.index != right_end - right.index { return false; }
    var a = left.index;
    var b = right.index;
    while a < left_end {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let x = left.owner.tokens[a];
        let y = right.owner.tokens[b];
        if x.kind != y.kind || x.flags != y.flags || x.c != y.c || x.next - a != y.next - b { return false; }
        if goose_wire_tape::text_kind(x.kind) {
            let xb = goose_wire_tape::ValueRef { left.owner, left.epoch, a };
            let yb = goose_wire_tape::ValueRef { right.owner, right.epoch, b };
            let xt, xok = goose_wire_tape::bytes(xb, ws);
            let yt, yok = goose_wire_tape::bytes(yb, ws);
            if !xok || !yok || xt != yt { return false; }
        } else if x.a != y.a || x.b != y.b { return false; }
        let xv = goose_wire_tape::ValueRef { left.owner, left.epoch, a };
        let yv = goose_wire_tape::ValueRef { right.owner, right.epoch, b };
        let xn, has_x = goose_wire_tape::annotation(xv, ws);
        let yn, has_y = goose_wire_tape::annotation(yv, ws);
        if has_x != has_y { return false; }
        if has_x {
            let xs = xn.type_offset as i64;
            let xe = (xn.type_offset + xn.type_length) as i64;
            let ys = yn.type_offset as i64;
            let ye = (yn.type_offset + yn.type_length) as i64;
            let xvs = xn.variant_offset as i64;
            let xve = (xn.variant_offset + xn.variant_length) as i64;
            let yvs = yn.variant_offset as i64;
            let yve = (yn.variant_offset + yn.variant_length) as i64;
            let xt = left.owner.bytes[xs..xe];
            let yt = right.owner.bytes[ys..ye];
            let xvname = left.owner.bytes[xvs..xve];
            let yvname = right.owner.bytes[yvs..yve];
            if xt != yt || xvname != yvname || xn.field_id != yn.field_id { return false; }
        }
        a++;
        b++;
    }
    return true;
}

namespace goose_wire_avl;
import std;
import binary;
import workspace;

// Intrusive AVL links are one-based so zero denotes an empty subtree. Callers
// keep keys in their original storage. This private order is never wire order.
// https://xlinux.nist.gov/dads/HTML/avltree.html
// Length first avoids scanning unrelated keys. Admit each bounded block
// before reading it, including the comparison charge with the first block.
fn compare(a: const u8[:], b: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> i32, bool {
    if a.len != b.len || a.len == 0 {
        let order: i32 = if a.len < b.len { -1 } else if a.len > b.len { 1 } else { 0 };
        return order, goose_wire_workspace::key_work(ws, 1, offset);
    }
    var at: i64 = 0;
    while at < a.len {
        let count = min(64, a.len - at);
        if !goose_wire_workspace::key_work(ws, count as u64 + (if at == 0 { 1 } else { 0 }), offset) { return 0, false; }
        let end = at + count;
        while end - at >= 8 {
            let x = binary::u64be(a, at);
            let y = binary::u64be(b, at);
            if x != y {
                let order: i32 = if x < y { -1 } else { 1 };
                return order, goose_wire_workspace::cancellation_probe(ws, count as u64, offset);
            }
            at += 8;
        }
        while at < end && a[at] == b[at] { at++; }
        if !goose_wire_workspace::cancellation_probe(ws, count as u64, offset) { return 0, false; }
        if at < end { return if a[at] < b[at] { -1 } else { 1 }, true; }
    }
    return 0, true;
}

// The minimum number of nodes at height h is F(h+2)-1, so a u32-indexed
// tree needs fewer than 48 ancestors. No allocation or recursive descent.
struct Path { parents: u32[..48] = [], right: u64 = 0 }
fn descend(path: Path&, id: u32, right: bool) {
    path.parents.push(id);
    path.right = (path.right << 1) | (if right { 1 } else { 0 });
}
fn height<N>(pool: N[:], id: u32) -> u8 { if id == 0 { return 0; } return pool[id - 1].height; }
fn update_height<N>(pool: N[:], id: u32) {
    let h = max(height(pool, pool[id - 1].left), height(pool, pool[id - 1].right));
    pool[id - 1].height = h + 1;
}
fn rotate<N>(pool: N[:], id: u32, left: bool) -> u32 {
    let root = if left { pool[id - 1].right } else { pool[id - 1].left };
    if left {
        pool[id - 1].right = pool[root - 1].left;
        pool[root - 1].left = id;
    } else {
        pool[id - 1].left = pool[root - 1].right;
        pool[root - 1].right = id;
    }
    update_height(pool, id);
    update_height(pool, root);
    return root;
}
fn balance<N>(pool: N[:], id: u32) -> u32 {
    let l = pool[id - 1].left;
    let r = pool[id - 1].right;
    let left = height(pool, l);
    let right = height(pool, r);
    if left > right + 1 {
        if height(pool, pool[l - 1].right) > height(pool, pool[l - 1].left) {
            let rotated = rotate(pool, l, true);
            pool[id - 1].left = rotated;
        }
        return rotate(pool, id, false);
    }
    if right > left + 1 {
        if height(pool, pool[r - 1].left) > height(pool, pool[r - 1].right) {
            let rotated = rotate(pool, r, false);
            pool[id - 1].right = rotated;
        }
        return rotate(pool, id, true);
    }
    pool[id - 1].height = max(left, right) + 1;
    return id;
}
// Charge the return path before publishing the leaf. Relinking cannot fail.
fn attach<N>(pool: N[:], path: Path&) -> u32 {
    var id = pool.len as u32;
    var grew = true;
    while path.parents.len != 0 {
        let parent = path.parents[path.parents.len - 1];
        path.parents.pop();
        if (path.right & 1) != 0 { pool[parent - 1].right = id; }
        else { pool[parent - 1].left = id; }
        // A rotation can change the subtree root without changing its height.
        // Reconnect it once, then leave all higher ancestors untouched.
        if !grew { return if path.parents.len == 0 { parent } else { path.parents[0] }; }
        path.right >>= 1;
        let before = pool[parent - 1].height;
        id = balance(pool, parent);
        grew = pool[id - 1].height > before;
    }
    return id;
}

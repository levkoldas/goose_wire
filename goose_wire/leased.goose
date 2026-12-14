namespace goose_wire_leased;
import std;
import model;
import error;
import workspace;
import tape;
import raw;
import descriptor;
import api;
import source;
import json_format;
import cbor_stream;
import msgpack_stream;
import postcard_stream;

fn finish<P>(parser: P&, lease: goose_wire_raw::InputLease&, start: u64, length: u64,
             document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if !goose_wire_tape::bind_source(document, lease.identity, lease.epoch, start, ws) { return 0, false; }
    let result = goose_wire_source::feed(parser, lease.bytes[(start as i64)..((start + length) as i64)], true, document, ws);
    return result.consumed, result.status == goose_wire_source::Status.ValueComplete;
}
// Parsing still owns its decoded tape/arena. Lease metadata identifies the
// immutable source span actually read; it does not make a copied tape borrowed.
fn parse(lease: goose_wire_raw::InputLease&, start: u64, length: u64,
         source_format: goose_wire_model::Format, exact: bool,
         document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
         options: goose_wire_api::Options = goose_wire_api::Options {}) -> u64, bool {
    if !lease.active || lease.retired || lease.identity == 0 ||
       start > lease.bytes.len as u64 || length > lease.bytes.len as u64 - start {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, start, "leased parsing requires a live immutable source span");
        return 0, false;
    }
    match source_format {
        JSON => {
            var parser = goose_wire_json::Parser {};
            if !goose_wire_json::begin(parser, document, ws, exact) { return 0, false; }
            return finish(parser, lease, start, length, document, ws);
        },
        CBOR => {
            var parser = goose_wire_cbor_stream::Parser {};
            if !goose_wire_cbor_stream::begin(parser, document, ws, exact) { return 0, false; }
            return finish(parser, lease, start, length, document, ws);
        },
        MessagePack => {
            var parser = goose_wire_msgpack_stream::Parser {};
            if !goose_wire_msgpack_stream::begin(parser, document, ws, exact, options.msgpack) { return 0, false; }
            return finish(parser, lease, start, length, document, ws);
        },
        Postcard => {
            var parser = goose_wire_postcard_stream::Parser {};
            if !goose_wire_postcard_stream::begin(parser, graph, root_type, document, ws, exact) { return 0, false; }
            var input = goose_wire_source::PostcardInput { parser, graph };
            return finish(input, lease, start, length, document, ws);
        },
        _ => {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, start, "leased parsing requires a wire source");
            return 0, false;
        },
    }
}

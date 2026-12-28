const vector_gate = @import("../../../mir/vector_gate.zig");
const encode = @import("x86_64_gen");

const gate = vector_gate.Gate(encode, "sse");

pub const unit_name = "sse";
pub const partialVectors = gate.partialVectors;
pub const typeSupported = gate.typeSupported;
pub const opName = gate.opName;
pub const opSupported = gate.opSupported;
pub const opCost = gate.opCost;
pub const lowerGate = gate.lowerGate;
pub const avx2LowerGate = vector_gate.Gate(encode, "avx2").lowerGate;

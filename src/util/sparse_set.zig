//! A set of state IDs with O(1) insert, membership and clear, that keeps
//! insertion order. Insertion order is thread priority in the PikeVM.

const std = @import("std");
const StateID = @import("../core.zig").StateID;

pub const SparseSet = struct {
    dense: []StateID,
    sparse: []StateID,
    count: usize = 0,

    pub fn init(gpa: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!SparseSet {
        const dense = try gpa.alloc(StateID, capacity);
        errdefer gpa.free(dense);
        const sparse = try gpa.alloc(StateID, capacity);
        // Any value works for unused entries; zero keeps tools quiet.
        @memset(sparse, 0);
        @memset(dense, 0);
        return .{ .dense = dense, .sparse = sparse };
    }

    pub fn deinit(self: *SparseSet, gpa: std.mem.Allocator) void {
        gpa.free(self.dense);
        gpa.free(self.sparse);
    }

    pub fn len(self: *const SparseSet) usize {
        return self.count;
    }

    /// Returns false if `id` was already present.
    pub fn insert(self: *SparseSet, id: StateID) bool {
        if (self.contains(id)) return false;
        self.dense[self.count] = id;
        self.sparse[id] = @intCast(self.count);
        self.count += 1;
        return true;
    }

    pub fn contains(self: *const SparseSet, id: StateID) bool {
        const i = self.sparse[id];
        return i < self.count and self.dense[i] == id;
    }

    pub fn clear(self: *SparseSet) void {
        self.count = 0;
    }

    pub fn items(self: *const SparseSet) []const StateID {
        return self.dense[0..self.count];
    }
};

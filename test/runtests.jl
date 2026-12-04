using Test
using CelerisRoute
using LinearAlgebra
using Random
using SparseArrays
using StableRNGs

include("reference.jl")

# Run a subset with `Pkg.test(test_args = ["graph", "dag"])`.
const SUITES = ["states", "graph", "dag", "rcsp", "pricing", "batch", "fleet", "guarantees",
                "allocations", "library", "examples", "readme", "neutral", "coluna"]
const SELECTED = isempty(ARGS) ? SUITES : ARGS

@testset "CelerisRoute" begin
    for suite in SUITES
        suite in SELECTED || continue
        file = joinpath(@__DIR__, "test_$suite.jl")
        isfile(file) && include(file)
    end
end

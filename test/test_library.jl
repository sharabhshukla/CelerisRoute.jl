# Loading the native library and its ABI version.

@testset "library" begin
    @test isfile(CelerisRoute.library_path())
    @test CelerisRoute.abi_version() == CelerisRoute.ABI_VERSION == 1
    @test CelerisRoute.core_version() isa VersionNumber
    @test CelerisRoute.check_abi_version(1) === nothing
    error = try CelerisRoute.check_abi_version(2) catch e; e end
    @test error isa ErrorException && occursin("ABI version 2", error.msg) &&
          occursin("needs ABI version 1", error.msg)
    @test_throws ArgumentError CelerisRoute.set_library_path!("/no/such/library.so")
    @test tbb_available() isa Bool
    @test tbb_available() == (tbb_version() !== nothing)
    # Every native error code becomes a typed Julia exception.
    @test_throws ArgumentError Graph(num_vertices = 2^33)
    @test CyclicGraphError <: CelerisRouteError && NotImplementedError <: CelerisRouteError
    @test sprint(showerror, NotImplementedError("x")) == "NotImplementedError: x"
    # Without Coluna loaded, ColunaPricer says what to load.
    if Base.get_extension(CelerisRoute, :CelerisRouteColunaExt) === nothing
        error = try ColunaPricer(nothing, nothing; variables = identity) catch e; e end
        @test error isa ErrorException && occursin("Coluna", error.msg)
    end
end

# Port of tests/test_states.py. Ids are 1-based: the Python id plus one.

const PORTS = ["Singapore", "Dubai", "Rotterdam", "Houston", "Mumbai"]
const INVENTORY = [0.0, 0.25, 0.50, 0.75, 1.0]
vessel_states() = StateSpace(day = 1:35, port = PORTS, inventory = INVENTORY)

@testset "states" begin
    @testset "size, shape and names" begin
        s = vessel_states()
        @test length(s) == 875
        @test CelerisRoute.shape(s) == (35, 5, 5) == size(s)
        @test dimension_names(s) == (:day, :port, :inventory)
        @test dimensions(s).port == PORTS
        @test sprint(show, s) == "StateSpace(day=35, port=5, inventory=5; size=875)"
    end

    @testset "ids are mixed radix in declaration order" begin
        s = vessel_states()
        # Row-major: the last dimension varies fastest; ids start at 1.
        @test id(s, (1, "Singapore", 0.0)) == 1
        @test id(s, (1, "Singapore", 0.25)) == 2
        @test id(s, (1, "Dubai", 0.0)) == 6
        @test id(s, (2, "Singapore", 0.0)) == 26
        @test id(s, (35, "Mumbai", 1.0)) == 875
        @test id(s, (4, "Dubai", 0.25)) == 3 * 25 + 1 * 5 + 1 + 1
    end

    @testset "keyword, tuple and named-tuple forms agree" begin
        s = vessel_states()
        expected = id(s, (4, "Dubai", 0.25))
        @test id(s; day = 4, port = "Dubai", inventory = 0.25) == expected
        @test id(s; inventory = 0.25, day = 4, port = "Dubai") == expected
        @test id(s, (day = 4, port = "Dubai", inventory = 0.25)) == expected
        @test id(s, Dict(:day => 4, :port => "Dubai", :inventory => 0.25)) == expected
    end

    @testset "decode inverts id for every state" begin
        s = vessel_states()
        for (state_id, state) in enumerate((d, p, x) for d in 1:35 for p in PORTS for x in INVENTORY)
            @test decode(s, state_id) == state
            @test id(s, state) == state_id
        end
    end

    @testset "iteration matches decode" begin
        s = StateSpace(a = [3, 1, 2], b = ["x", "y"])
        @test collect(s) == [decode(s, i) for i in 1:length(s)]
        @test decode(s, 1) == (3, "x")   # insertion order, not sorted order
    end

    @testset "decode_many" begin
        s = vessel_states()
        @test decode_many(s, [1, 87, 875]) == [decode(s, i) for i in [1, 87, 875]]
        @test decode_many(s, Int[]) == []
    end

    @testset "vectorised ids match scalar ids" begin
        s = vessel_states()
        rng = StableRNG(0)
        days = rand(rng, 1:35, 200)
        ports = rand(rng, PORTS, 200)
        inventory = rand(rng, INVENTORY, 200)
        expected = [id(s, (d, p, i)) for (d, p, i) in zip(days, ports, inventory)]
        @test ids(s, days, ports, inventory) == expected
        @test ids(s; day = days, port = ports, inventory = inventory) == expected
        @test ids(s, 1:35, "Dubai", 0.5) == [id(s, (d, "Dubai", 0.5)) for d in 1:35]
    end

    @testset "supported value types" begin
        s = StateSpace(number = [10, 20], real = [0.5, 1.5], text = ["a", "b"],
                       pair = [(0, "pre"), (0, "post"), (1, "pre")])
        @test size(s) == (2, 2, 2, 3)
        state = (20, 1.5, "b", (0, "post"))
        @test decode(s, id(s, state)) == state
        @test state in s
        @test !((20, 1.5, "b", (9, "post")) in s)
    end

    @testset "large space is not materialised" begin
        s = StateSpace(a = 0:10^6-1, b = 0:10^6-1, c = 0:10^6-1)
        @test length(s) == 10^18
        last_state = (10^6 - 1, 10^6 - 1, 10^6 - 1)
        @test id(s, last_state) == 10^18
        @test decode(s, 10^18) == last_state
    end

    @testset "range with step" begin
        s = StateSpace(t = 10:-3:1)   # 10, 7, 4, 1
        @test [id(s, (t,)) for t in (10, 7, 4, 1)] == [1, 2, 3, 4]
        @test_throws InvalidStateError id(s, (8,))
    end

    @testset "equality" begin
        a = StateSpace(x = [1, 2], y = ["p", "q"])
        @test a == StateSpace(x = [1, 2], y = ["p", "q"])
        @test a != StateSpace(x = [2, 1], y = ["p", "q"])
        @test a != StateSpace(y = ["p", "q"], x = [1, 2])
    end

    @testset "pair constructor for any name" begin
        s = StateSpace("class" => [1, 2], "id" => ["u", "v"])
        @test dimension_names(s) == (:class, :id)
        @test id(s, Dict("class" => 2, "id" => "u")) == 3
    end

    @testset "duplicates are rejected" begin
        @test_throws ArgumentError StateSpace(day = 0:2, port = ["Dubai", "Doha", "Dubai"])
        # 1 and 1.0 are the same dictionary key, hence the same state value.
        @test_throws ArgumentError StateSpace(level = [1, 1.0])
    end

    @testset "empty and malformed dimensions are rejected" begin
        @test_throws ArgumentError StateSpace()
        @test_throws ArgumentError StateSpace(day = Int[])
        @test_throws ArgumentError StateSpace(port = "Dubai")   # a string is not a list of values
        @test_throws ArgumentError StateSpace(level = [0.0, NaN])
    end

    @testset "unknown values are rejected" begin
        s = vessel_states()
        @test_throws InvalidStateError id(s, (4, "Atlantis", 0.25))
        @test_throws InvalidStateError id(s, (36, "Dubai", 0.25))
        @test_throws InvalidStateError id(s, (4, "Dubai", 0.3))
        @test_throws InvalidStateError id(s; day = 4, port = "Dubai")                  # inventory missing
        @test_throws InvalidStateError id(s; day = 4, port = "Dubai", inventory = 0.25, speed = 3)
        @test_throws InvalidStateError id(s, (4, "Dubai"))
        @test_throws ArgumentError id(s, 86)                 # an id is not a state
        @test_throws ArgumentError id(s, [4, "Dubai", 0.25]) # a vector is not a state
        @test_throws ArgumentError id(s)
    end

    @testset "out-of-range ids are rejected" begin
        s = vessel_states()
        for bad in (0, 876, 10^9, -1)
            @test_throws InvalidStateError decode(s, bad)
        end
        @test_throws MethodError decode(s, 1.5)
        @test_throws InvalidStateError decode_many(s, [1, 876])
    end

    @testset "vectorised ids reject unknown values" begin
        s = vessel_states()
        @test_throws InvalidStateError ids(s, [1, 99], "Dubai", 0.0)
        @test_throws InvalidStateError ids(s, [1, 2], ["Dubai", "Atlantis"], 0.0)
        @test_throws InvalidStateError ids(s, [1, 2], "Dubai", [0.0, 0.3])
        @test_throws DimensionMismatch ids(s, [1, 2, 3], ["Dubai", "Mumbai"], 0.0)
    end
end

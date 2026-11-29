import DataFrames
using DataFrames: DataFrame
using SBMLToolkitTestSuite: _matches_reference, to_concentrations
using Test

struct TestTrajectory
    t::Vector{Float64}
    data::DataFrame
end

DataFrames.DataFrame(sol::TestTrajectory) = copy(sol.data)

@testset "Reference trajectory verification" begin
    model = (; species = Dict(), compartments = Dict())
    times = [0.0, 1.0]
    reference = DataFrame(time = times, product = [1.0, 1.0])
    solution = TestTrajectory(
        times, DataFrame(:timestamp => times, Symbol("product(t)") => [2.0, 2.0])
    )
    actual = to_concentrations(solution, model, reference, Dict())
    @test names(actual) == ["time", "product"]
    @test !_matches_reference(actual, reference)

    solution.data[!, Symbol("product(t)")] .= 1.0
    @test _matches_reference(to_concentrations(solution, model, reference, Dict()), reference)
    @test !_matches_reference(DataFrame(time = times), reference)

    long_times = [0.0, 1000.0]
    reference = DataFrame(time = long_times, x = [1.0, 1.0])
    actual = DataFrame(time = long_times, x = [2.0, 2.0])
    @test !_matches_reference(actual, reference)

    actual.large = [1000.0, 1000.0]
    reference.large = actual.large
    @test !_matches_reference(actual, reference)

    @test !_matches_reference(
        DataFrame(time = [0.0, 1.0001], x = [1.0, 1.0]),
        DataFrame(time = times, x = [1.0, 1.0])
    )

    model = (;
        species = Dict(
            "output" => (; compartment = "cell", initial_amount = nothing, initial_concentration = 1.0)
        ),
        compartments = Dict("cell" => (; size = 2.0)),
    )
    reference = DataFrame(time = times, output = [1.0, 1.0])
    solution = TestTrajectory(times, DataFrame(timestamp = times, output = [2.0, 2.0]))
    @test _matches_reference(to_concentrations(solution, model, reference, Dict()), reference)
end

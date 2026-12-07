import DataFrames
using DataFrames: DataFrame
using SBMLToolkitTestSuite: _matches_reference, to_concentrations, verify_case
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

# Only S1 is an unknown: S2 is a constant species, S3 follows an assignment rule, S4 is a
# boundary species and k2 is bound by an initial assignment.
const ELIMINATED_OUTPUT_SBML = """
<?xml version="1.0" encoding="UTF-8"?>
<sbml xmlns="http://www.sbml.org/sbml/level3/version2/core" level="3" version="2">
  <model id="eliminated_outputs">
    <listOfCompartments>
      <compartment id="cell" spatialDimensions="3" size="1" constant="true"/>
    </listOfCompartments>
    <listOfSpecies>
      <species id="S1" compartment="cell" initialAmount="0.001" hasOnlySubstanceUnits="false" boundaryCondition="false" constant="false"/>
      <species id="S2" compartment="cell" initialAmount="0.0015" hasOnlySubstanceUnits="false" boundaryCondition="true" constant="true"/>
      <species id="S3" compartment="cell" hasOnlySubstanceUnits="false" boundaryCondition="false" constant="false"/>
      <species id="S4" compartment="cell" initialAmount="0.002" hasOnlySubstanceUnits="false" boundaryCondition="true" constant="false"/>
    </listOfSpecies>
    <listOfParameters>
      <parameter id="k1" value="1.05" constant="true"/>
      <parameter id="k2" constant="true"/>
    </listOfParameters>
    <listOfInitialAssignments>
      <initialAssignment symbol="k2">
        <math xmlns="http://www.w3.org/1998/Math/MathML">
          <apply><plus/><ci>k1</ci><cn>0.1</cn></apply>
        </math>
      </initialAssignment>
    </listOfInitialAssignments>
    <listOfRules>
      <assignmentRule variable="S3">
        <math xmlns="http://www.w3.org/1998/Math/MathML">
          <apply><times/><ci>k1</ci><ci>S2</ci></apply>
        </math>
      </assignmentRule>
    </listOfRules>
    <listOfReactions>
      <reaction id="r1" reversible="false">
        <listOfReactants>
          <speciesReference species="S1" stoichiometry="1" constant="true"/>
        </listOfReactants>
        <listOfProducts>
          <speciesReference species="S4" stoichiometry="1" constant="true"/>
        </listOfProducts>
        <kineticLaw>
          <math xmlns="http://www.w3.org/1998/Math/MathML">
            <apply><times/><ci>cell</ci><ci>k2</ci><ci>S1</ci></apply>
          </math>
        </kineticLaw>
      </reaction>
    </listOfReactions>
  </model>
</sbml>
"""

@testset "Reference outputs eliminated from the unknowns" begin
    times = collect(0.0:0.5:5.0)
    reference = DataFrame(
        time = times, S1 = 0.001 .* exp.(-1.15 .* times), S2 = fill(0.0015, length(times)),
        S3 = fill(1.05 * 0.0015, length(times)), S4 = fill(0.002, length(times)),
        k1 = fill(1.05, length(times)), k2 = fill(1.15, length(times))
    )
    settings = Dict("start" => 0, "duration" => 5.0, "absolute" => 1.0e-10, "relative" => 1.0e-8)

    mktempdir() do logdir
        verify(ref) = verify_case(
            "fixture", logdir; verbose = false,
            reader = _ -> (ELIMINATED_OUTPUT_SBML, settings, ref)
        )

        _, _, res, err, k, _ = verify(reference)
        @test (res, err, k) == (true, "", 6)
        @test readline(joinpath(logdir, "SBMLTk_fixture.csv")) == join(names(reference), ",")

        capitalized = DataFrames.rename(reference, :time => :Time)
        _, _, res, err, k, _ = verify(capitalized)
        @test (res, err, k) == (true, "", 6)

        @testset "wrong $name" for name in names(reference)[2:end]
            wrong = copy(reference)
            wrong[!, name] = 2 .* wrong[!, name]
            _, _, res, err, k, _ = verify(wrong)
            @test (res, err, k) == (false, "", 6)
        end

        unresolved = copy(reference)
        unresolved.absent = zero(times)
        _, _, res, err, k, _ = verify(unresolved)
        @test (res, err, k) == (false, "", 6)
    end
end

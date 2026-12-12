using Xunit;

namespace JsonAdapter.Tests;

/// <summary>
/// Serializes the test classes that reset the upload sweep's
/// once-per-interval gate (contract B.9.3) by reflection — the conformance
/// harness (every case) and the tracking tests (the two sweep tests).
/// The gate is a static in production, so xUnit's default parallel
/// execution let one class's reset or sweep consume (or stamp) the slot
/// another class was about to use, which flaked the sweep cases (95/96).
/// DisableParallelization keeps these classes sequential with respect to
/// each other (tests within a class already run sequentially). Classes
/// outside the collection still run in parallel with them, but none of
/// them performs a tracked v3 upload (the sweep only runs when tracking
/// is configured), so none of them reads or writes the gate.
/// </summary>
[CollectionDefinition(Name, DisableParallelization = true)]
public sealed class UploadSweepCollection
{
    public const string Name = "Upload sweep gate";
}

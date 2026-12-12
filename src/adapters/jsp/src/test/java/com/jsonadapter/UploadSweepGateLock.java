package com.jsonadapter;

/**
 * Serializes the tests that reset the upload sweep's once-per-interval
 * gate (contract B.9.3) by reflection: {@code V3ConformanceTest} (every
 * case) and {@code UploadTrackingTest} (its {@code @BeforeEach}). The gate
 * is a static in production, so if these classes ever run in parallel (a
 * future JUnit parallel configuration) one class's reset or sweep could
 * consume (or stamp) the slot another class was about to use — the race
 * that flaked the .NET sweep cases. Surefire runs test classes
 * sequentially today, so the lock is uncontended; it keeps that true
 * under parallel execution too. Tests inside one class already run
 * sequentially under JUnit's defaults. Other upload tests perform no
 * tracked v3 upload (the sweep only runs when tracking is configured),
 * so they never read or write the gate and need no lock.
 */
final class UploadSweepGateLock {
    static final Object LOCK = new Object();

    private UploadSweepGateLock() {
    }
}

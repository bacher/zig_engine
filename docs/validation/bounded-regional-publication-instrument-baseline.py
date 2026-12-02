"""Add reporting and force fresh opt-in benchmark runs at 43f45e2.

Usage: python3 <this-file> /absolute/path/to/baseline-checkout
"""
from pathlib import Path
import sys

path = Path(sys.argv[1]) / 'src/voxel_app/quarry_workload_benchmark.zig'
s = path.read_text()
fields = '''    baselines: u64 = 0,
    deltas: u64 = 0,
    checks: u64 = 0,
    unavailable: u64 = 0,
    peak_jobs: usize = 0,
'''
s = s.replace('    resyncs: u64 = 0,\n', '    resyncs: u64 = 0,\n' + fields)
s = s.replace('''                self.bytes += update.ownedBytes();''', '''                switch (update.data) {
                    .baseline => self.baselines += 1,
                    .changes => self.deltas += 1,
                    .check => self.checks += 1,
                    .unavailable => self.unavailable += 1,
                }
                self.bytes += update.ownedBytes();''', 1)
s = s.replace('''                _ = try self.cache.apply(a, update);''', '''                _ = try self.cache.apply(a, update);
                self.peak_jobs = @max(self.peak_jobs, self.cache.jobs.count());''', 1)
s = s.replace('    replicas: usize = 0,\n', '    replicas: usize = 0,\n    regions: usize = 0,\n', 1)
s = s.replace('''            result.replicas += observer.cache.jobs.count();''', '''            result.replicas += observer.cache.jobs.count();
            result.regions += observer.cache.regions.count();
            result.baselines += observer.baselines;
            result.deltas += observer.deltas;
            result.checks += observer.checks;
            result.unavailable += observer.unavailable;
            result.peak_jobs += observer.peak_jobs;''', 1)
s = s.replace('''            .replicas = self.replicas,''', '''            .replicas = self.replicas,
            .regions = self.regions,
            .baselines = self.baselines - before.baselines,
            .deltas = self.deltas - before.deltas,
            .checks = self.checks - before.checks,
            .unavailable = self.unavailable - before.unavailable,
            .peak_jobs = self.peak_jobs,''', 1)
s = s.replace('''    const join = join_start.elapsed();''', '''    const join = join_start.elapsed();
    reportObservers(config, observers.len, "initial_join", join, ObserverCounters.read(observers));''', 1)
s = s.replace('''client_pump_cpu_ms={d:.3}\\n", .{''', '''client_pump_cpu_ms={d:.3} subscribed_regions={d} baseline_queries={d} delta_queries={d} check_queries={d} unavailable_queries={d} lifetime_peak_replica_jobs={d}\\n", .{''', 1)
s = s.replace('''value.replicas, ms(value.cpu_ns),''', '''value.replicas, ms(value.cpu_ns), value.regions, value.baselines, value.deltas, value.checks, value.unavailable, value.peak_jobs,''', 1)
path.write_text(s)

# Zig's .zig_test run step otherwise permits cached benchmark output.
build = Path(sys.argv[1]) / 'build.zig'
text = build.read_text()
text = text.replace('b.step("bench-quarry-workload", "Measure automatic quarry service work with explicit optional probe limits (ReleaseFast; see docs/validation/quarry-workload.md)").dependOn(&b.addRunArtifact(quarry_workload_benchmark).step);', 'const run_quarry_workload_benchmark = b.addRunArtifact(quarry_workload_benchmark);\n    run_quarry_workload_benchmark.has_side_effects = true;\n    b.step("bench-quarry-workload", "Measure automatic quarry service work with explicit optional probe limits (ReleaseFast; see docs/validation/quarry-workload.md)").dependOn(&run_quarry_workload_benchmark.step);', 1)
build.write_text(text)

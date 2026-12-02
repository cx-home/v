// vgc_pace_one_cost_test.v — a stop paced as ONE allocating thread reads its mark as one
// marker would have run it: markers shorten the stop, they do not shrink the headroom
// (https://github.com/cx-home/cx-core-code/issues/324).
//
// cx's built w26 (one program thread, 11 MB marked) on pbm1: on one marker a cycle took
// 2.25 ms, read over 10 % of the mutator interval at 8 and at 16 MB of headroom, and the
// headroom climbed to its cap (22.9 MB): 81 collections a million rows. On four markers
// (the one-thread floor, vgc_mark_one_over_line) the collecting thread saw 0.85 ms, which
// read 8 % at 8 MB — inside the band — so the headroom stayed at its 8 MB floor and the
// run collected 200 times a million rows: 396 x 0.85 ms against 156 x 2.25 ms over 2M
// rows, the markers' gain taken back (gen 1M 2,183-2,412 ms against 2,164-2,182 with the
// floor off; cells pbm1-n324m1, pbm1-n324c2).
// Bar (white-box, vgc_pace_one_cost_selftest): the four-marker cycle reads what the
// one-marker cycle read (its one-marker estimate, else the markers' summed time); equal
// work never reads cheaper on more markers; a stop paced as several, and
// VGC_PACE_ONE_WORK=0, read the pause as before.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_pace_one_cost_test.v
module main

fn test_a_stop_paced_as_one_reads_its_mark_as_one_marker_would_run_it() {
	rc := vgc_pace_one_cost_selftest()
	assert rc == 0, 'vgc_pace_one_cost_selftest check ${rc}'
}

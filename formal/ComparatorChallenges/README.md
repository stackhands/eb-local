# Comparator challenges

`formal/ComparatorChallenges/EnvUndoModel.lean` is the vocabulary for the env undo and dev language theorems.
`formal/ComparatorChallenges/LookupPathModel.lean` is the vocabulary for the lookup PATH.
`formal/ComparatorChallenges/SessionEnvModel.lean` is the vocabulary for the env path the site session records.
`formal/ComparatorChallenges/Model.lean` is the vocabulary for the readiness theorems.
`formal/ComparatorChallenges/RealPathModel.lean` is the vocabulary for the real path.
`formal/ComparatorChallenges/OptionDigitsModel.lean` is the vocabulary for the option digits.
`formal/ComparatorChallenges/CwdNameModel.lean` is the vocabulary for the directory entry.
`formal/ComparatorChallenges/ProbeTextModel.lean` is the vocabulary for the quoted path, standard error and usage width.
`formal/ComparatorChallenges/InnerEbStackModel.lean` is the vocabulary for the eb-stack on the inner PATH of the zero-skip test.
`formal/ComparatorChallenges/CvmfsexecEntryModel.lean` is the vocabulary for the opt-in cvmfsexec entry.
`formal/ComparatorChallenges/EnvApplyModel.lean` is the vocabulary for the env apply steps.
`formal/ComparatorChallenges/DevLockModel.lean` is the vocabulary for the dev lock and static steps.
`formal/ComparatorChallenges/StaticProbeModel.lean` is the vocabulary for the static compiler probe.
`formal/ComparatorChallenges/LmodProbeModel.lean` is the vocabulary for the Lmod init probe.
`formal/ComparatorChallenges/CvmfsexecScopeModel.lean` is the vocabulary for the cvmfsexec marker and the lookup of the program.
`formal/ComparatorChallenges/ShimPathModel.lean` is the vocabulary for the lookup of a site shim path.
`formal/ComparatorChallenges/MaskLookupModel.lean` is the vocabulary for the choice of the mask shim binary.
`formal/ComparatorChallenges/SiteBytesModel.lean` is the vocabulary for the bytes and status of the site fixtures.
`formal/ComparatorChallenges/SiteShimModel.lean` is the vocabulary for the site shim and its helpers.
`formal/ComparatorChallenges/LauncherModel.lean` is the vocabulary for the restore, install path and load steps of the build and extend launchers.
`formal/ComparatorChallenges/LmodInitsModel.lean` is the vocabulary for the choice and order of the Lmod init files.
`formal/ComparatorChallenges/ListSizeModel.lean` is the vocabulary for the module sizes and totals of the size listing.
`formal/ComparatorChallenges/VmGuestModel.lean` is the vocabulary for the guest setup steps and the guest test root.
`formal/ComparatorChallenges/MirrorLoadModel.lean` is the vocabulary for the environment changes and failure report of a mirror module load.
`formal/ComparatorChallenges/MountInfoModel.lean` is the vocabulary for the mount table escapes, the mount table entries and the callers of the shared parser.
`formal/ComparatorChallenges/ClosureSwapModel.lean` is the vocabulary for whether the backup is removed when the previous install is still live.
`formal/ComparatorChallenges/SettleGraceModel.lean` is the vocabulary for the grace deadline and the time left from that deadline.
`formal/ComparatorChallenges/SettleReapModel.lean` is the vocabulary for a zombie or a live member beside the group leader.
`formal/ComparatorChallenges/FixtureDoubleModel.lean` is the vocabulary for the install path and the effects of fixture operations.
`formal/ComparatorChallenges/ReleaseHookModel.lean` is the vocabulary for whether the release hook runs the tree binary or stops.
`formal/ComparatorChallenges/ReparentReportModel.lean` is the vocabulary for the signal delivery, wait and report steps of one worker.
`formal/ComparatorChallenges/VersionClassModel.lean` is the vocabulary for the byte classes that the version and variant checks keep.
`formal/ComparatorChallenges/AgedModel.lean` is the vocabulary for the cutoff check and the steps that record listed children.
`formal/ComparatorChallenges/ModuleHashModel.lean` is the vocabulary for the chunked replacement of a pattern under a length limit.
`formal/ComparatorChallenges/DirBufferModel.lean` is the vocabulary for the copied and borrowed names recorded from a reused buffer.
`formal/ComparatorChallenges/SourceFetchModel.lean` is the vocabulary for the choice of a verified reply from a cache entry and a list of sources.
`formal/ComparatorChallenges/ChallengeDiscoveryModel.lean` is the vocabulary for the choice of challenges from the entries of a directory and for the order of their builds and checks.
Each challenge module imports its vocabulary and verifies the statements that the comparator checks against the solution module.
`formal/EnvUndo.lean` and `formal/DevLang.lean` import the same vocabulary and Lean 4 checks those statements.
`formal/LookupPath.lean` imports `formal/ComparatorChallenges/LookupPathModel.lean`.
`formal/SessionEnv.lean` imports `formal/ComparatorChallenges/SessionEnvModel.lean`.
`formal/Readiness.lean` imports `formal/ComparatorChallenges/Model.lean`.
`formal/RealPath.lean` imports `formal/ComparatorChallenges/RealPathModel.lean`.
`formal/OptionDigits.lean` imports `formal/ComparatorChallenges/OptionDigitsModel.lean`.
`formal/CwdName.lean` imports `formal/ComparatorChallenges/CwdNameModel.lean`.
`formal/ProbeText.lean` imports `formal/ComparatorChallenges/ProbeTextModel.lean`.
`formal/InnerEbStack.lean` imports `formal/ComparatorChallenges/InnerEbStackModel.lean`.
`formal/CvmfsexecEntry.lean` imports `formal/ComparatorChallenges/CvmfsexecEntryModel.lean`.
`formal/EnvApply.lean` imports `formal/ComparatorChallenges/EnvApplyModel.lean`.
`formal/DevLock.lean` imports `formal/ComparatorChallenges/DevLockModel.lean`.
`formal/StaticProbe.lean` imports `formal/ComparatorChallenges/StaticProbeModel.lean`.
`formal/LmodProbe.lean` imports `formal/ComparatorChallenges/LmodProbeModel.lean`.
`formal/CvmfsexecScope.lean` imports `formal/ComparatorChallenges/CvmfsexecScopeModel.lean`.
`formal/ShimPath.lean` imports `formal/ComparatorChallenges/ShimPathModel.lean`.
`formal/MaskLookup.lean` imports `formal/ComparatorChallenges/MaskLookupModel.lean`.
`formal/SiteBytes.lean` imports `formal/ComparatorChallenges/SiteBytesModel.lean`.
`formal/SiteShim.lean` imports `formal/ComparatorChallenges/SiteShimModel.lean`.
`formal/Launcher.lean` imports `formal/ComparatorChallenges/LauncherModel.lean`.
`formal/LmodInits.lean` imports `formal/ComparatorChallenges/LmodInitsModel.lean`.
`formal/ListSize.lean` imports `formal/ComparatorChallenges/ListSizeModel.lean`.
`formal/VmGuest.lean` imports `formal/ComparatorChallenges/VmGuestModel.lean`.
`formal/MirrorLoad.lean` imports `formal/ComparatorChallenges/MirrorLoadModel.lean`.
`formal/MountInfo.lean` imports `formal/ComparatorChallenges/MountInfoModel.lean`.
`formal/ClosureSwap.lean` imports `formal/ComparatorChallenges/ClosureSwapModel.lean`.
`formal/SettleGrace.lean` imports `formal/ComparatorChallenges/SettleGraceModel.lean`.
`formal/SettleReap.lean` imports `formal/ComparatorChallenges/SettleReapModel.lean`.
`formal/FixtureDouble.lean` imports `formal/ComparatorChallenges/FixtureDoubleModel.lean`.
`formal/ReleaseHook.lean` imports `formal/ComparatorChallenges/ReleaseHookModel.lean`.
`formal/ReparentReport.lean` imports `formal/ComparatorChallenges/ReparentReportModel.lean`.
`formal/VersionClass.lean` imports `formal/ComparatorChallenges/VersionClassModel.lean`.
`formal/Aged.lean` imports `formal/ComparatorChallenges/AgedModel.lean`.
`formal/ModuleHash.lean` imports `formal/ComparatorChallenges/ModuleHashModel.lean`.
`formal/DirBuffer.lean` imports `formal/ComparatorChallenges/DirBufferModel.lean`.
`formal/SourceFetch.lean` imports `formal/ComparatorChallenges/SourceFetchModel.lean`.
`formal/ChallengeDiscovery.lean` imports `formal/ComparatorChallenges/ChallengeDiscoveryModel.lean`.
[Comparator](https://github.com/leanprover/comparator) checks that both modules state the same theorems.
It also checks that the solution uses only `propext`, `Quot.sound` and `Classical.choice`.

| Challenge | Theorems |
|---|---|
| `EnvUndo.lean` | `undo_restores_unchanged`, `undo_keeps_later_change`, `undo_reports_later_change`, `undo_is_idempotent` |
| `DevLang.lean` | `guard_fills_unset`, `guard_keeps_user`, `node_needs_module`, `node_fills_unset`, `cabal_needs_ghc`, `cabal_keeps_user`, `cabal_writes_when_loaded`, `cabal_ghc_options_in_section`, `scrub_off_unchanged`, `scrub_on_cleans` |
| `LookupPath.lean` | `failed_lookup_stays_failed`, `bin_pigz_is_found`, `failed_guard_lookup_stays_failed`, `bin_guard_is_found` |
| `SessionEnv.lean` | `session_env_survives_narrowed_path`, `session_env_keeps_recorded` |
| `Readiness.lean` | `octal_escape_decodes`, `under_stops_at_component_boundary`, `two_slash_root_stays_open`, `later_equal_mount_wins`, `fuse_cvmfs_is_cvmfs`, `local_before_upstream_passes`, `empty_option_exits_two` |
| `RealPath.lean` | `loop_remainder_stays_lexical`, `parent_steps_keep_their_count`, `long_directory_is_rebuilt` |
| `OptionDigits.lean` | `unicode_negative_number_is_value`, `single_underscore_separates_columns`, `columns_overflow_saturates`, `fuzz_artifact_keeps_coverage` |
| `CwdName.lean` | `indexed_entry_wins_over_earlier_mount`, `mount_is_used_when_index_misses`, `other_device_takes_first_match` |
| `ProbeText.lean` | `quoted_format_character_is_escaped`, `stderr_replaces_invalid_byte`, `usage_width_counts_code_points` |
| `InnerEbStack.lean` | `inner_path_holds_resolved_eb_stack`, `inner_run_has_no_skip` |
| `CvmfsexecEntry.lean` | `entry_follows_mount_kind`, `no_opt_in_runs_in_place`, `entry_argv_wraps_command`, `entry_does_not_reenter`, `child_status_passes_through` |
| `EnvApply.lean` | `pure_clears_loader`, `guard_failure_skips_extend`, `apply_starts_no_shell`, `assignment_stays_unexported`, `probe_failure_restores` |
| `DevLock.lean` | `cache_refusal_skips_assign`, `cpu_mismatch_skips_lock`, `version_mismatch_skips_lock`, `probe_failure_restores`, `match_loads_lock`, `apply_starts_no_shell` |
| `StaticProbe.lean` | `static_probe_runs_a_relative_compiler` |
| `LmodProbe.lean` | `doctor_skips_init_without_module`, `doctor_skips_unreadable_init`, `doctor_names_first_defining_init`, `probe_starts_no_shell` |
| `CvmfsexecScope.lean` | `mark_holds_under_its_entry`, `foreign_mark_lapses`, `unreadable_mark_holds`, `cmdfd_counts_in_user_namespace`, `lookup_keeps_local_order`, `bare_absent_name_uses_path`, `slashed_name_skips_path` |
| `ShimPath.lean` | `bare_name_in_cwd_resolves_here`, `slashed_arg0_is_kept`, `bare_name_absent_uses_path` |
| `MaskLookup.lean` | `mask_argument_follows_site_binaries` |
| `SiteBytes.lean` | `fixture_keeps_heredoc_newline`, `mountrepo_status_is_grep`, `failed_lookup_replaces_pigz_path`, `early_pigz_failure_keeps_path` |
| `SiteShim.lean` | `shim_keeps_argv`, `shim_runs_zig`, `missing_binary_has_no_bash_fallback`, `setting_strips_quotes`, `under_repo_needs_slash`, `failure_tally_exits_nonzero`, `release_refuses_same_version`, `mask_keeps_only_profile_bits`, `scratch_removed_on_exit` |
| `Launcher.lean` | `build_restores_kept_value`, `build_refuses_outside_versions`, `build_refuses_dotdot`, `extend_refuses_outside_root`, `extend_slash_root_accepts_absolute`, `extend_failed_load_keeps_status`, `extend_load_hides_plan_check`, `restore_reports_stderr` |
| `LmodInits.lean` | `doctor_eessi_is_locate_eessi`, `rejected_repo_is_absent`, `rejected_version_is_absent`, `leading_dot_version_is_absent`, `unset_values_use_defaults`, `failure_lists_located_order`, `failure_lists_named_order`, `doctor_skips_absent_eessi`, `doctor_names_first_defining_init`, `replay_failure_lists_recorded_order` |
| `ListSize.lean` | `reported_total_is_sum`, `foldl_add`, `reported_total_is_sum_any`, `bar_is_module_file`, `demo_zen2_skips_link`, `demo_zen4_counts_inode_once`, `foo_skips_dir_and_mount`, `seeded_bytes_are_listed`, `link_adds_nothing`, `mount_adds_nothing`, `bind_mount_adds_nothing`, `dir_adds_nothing`, `addFile_empty`, `addFile_same`, `one_file`, `second_name_once`, `seeded_columns`, `seeded_columns_are_grand`, `absent_adds_nothing`, `present_append`, `sumOf_append`, `columns_sum_to_reported` |
| `VmGuest.lean` | `guest_starts_no_shell`, `refusal_skips_command`, `user_command_keeps_argv`, `archdetect_stays_external`, `verified_command_runs`, `command_keeps_forwarded_env`, `guest_root_needs_no_host_cvmfs`, `command_keeps_forwarded_gcc`, `guest_root_leaves_host_cvmfs`, `refused_user_namespace_skips`, `refused_private_mount_skips`, `required_tools_fail_refused_user_namespace`, `required_tools_fail_refused_private_mount`, `verified_reads_job_cpu_view`, `command_gets_working_directory` |
| `MirrorLoad.lean` | `mirror_load_starts_no_shell`, `mirror_load_applies_in_order`, `mirror_load_unsets`, `mirror_load_reports_last_error`, `mirror_load_reports_nonzero`, `mirror_load_reports_success` |
| `MountInfo.lean` | `table_escape_decodes`, `table_bad_escape_stays`, `table_scan_left_to_right`, `table_buffer_limit`, `table_short_line_skipped`, `table_entry_fields`, `table_callers_read_entries`, `table_vm_decodes_target` |
| `ClosureSwap.lean` | `every_error_keeps_backup_when_live_changed`, `every_error_drops_backup_when_previous_still_live`, `landed_stop_keeps_backup`, `exchanged_needs_intervention_keeps_backup`, `intent_clear_after_exchange_keeps_backup`, `failed_after_exchange_keeps_backup`, `partial_fallback_keeps_backup`, `needs_intervention_before_rename_drops_backup`, `unlanded_failure_drops_backup`, `unlanded_refusal_drops_backup` |
| `SettleGrace.lean` | `remaining_at_arm`, `remains_until_the_budget`, `deadline_fits` |
| `SettleReap.lean` | `exit_between_scans_is_collected`, `first_zombie_is_collected`, `live_member_is_not_empty`, `no_member_is_empty`, `foreign_zombie_keeps_a_live_member`, `ignores_foreign_zombie` |
| `FixtureDouble.lean` | `control_install_is_honoured`, `cvmfs_install_uses_software`, `load_starts_no_shell` |
| `ReleaseHook.lean` | `release_hook_runs_this_tree`, `release_hook_stops_without_build` |
| `ReparentReport.lean` | `early_delivery_is_seen`, `early_delivery_reports`, `delivery_during_poll_reports`, `armed_wait_is_not_lost` |
| `VersionClass.lean` | `spelled_version_matches_zig`, `spelled_variant_matches_zig`, `utf8_nonascii_version_is_refused`, `utf8_nonascii_variant_is_refused`, `ascii_version_is_kept` |
| `Aged.lean` | `aged_keeps_older`, `aged_skips_newer`, `aged_records_clean_children`, `aged_records_sub`, `aged_appends_listed_children`, `aged_keeps_prior`, `aged_listing_survives_scan`, `aged_records_six`, `aged_records_sub_directory`, `aged_drain_keeps_recorded`, `aged_scan_keeps_listed`, `aged_append_keeps_prior` |
| `ModuleHash.lean` | `chunk_is_64k`, `limit_is_16m`, `model_is_smaller`, `empty_matches`, `straddle_matches`, `overlap_matches`, `triple_matches`, `exact_model_limit`, `one_past_model_limit`, `every_file_within_bound` |
| `DirBuffer.lean` | `copied_name_equals_listed`, `copied_handle_ignores_buffer`, `one_buffer_is_reused`, `fresh_buffer_adds_one`, `map_read_copied`, `copied_walk_survives_reuse`, `record_copied_stays`, `record_copied_all`, `copied_walk_keeps_name`, `borrowed_walk_loses_name`, `fresh_walk_two_buffers` |
| `SourceFetch.lean` | `fetch_build_verified`, `fetch_save_verified`, `fetch_cache_hit_used`, `fetch_first_verified`, `fetch_none_when_all_bad` |
| `ChallengeDiscovery.lean` | `every_json_found`, `other_entries_skipped`, `found_in_name_order`, `empty_set_refused`, `unnamed_challenge_refused`, `checked_equals_found`, `build_before_check` |

Each `.json` file names the challenge module, the solution module, the theorem names and the permitted axioms.
`formal/comparator_check.zig` discovers its challenges from the JSON files in `formal/ComparatorChallenges/`.
It takes every `*.json` file directly in `formal/ComparatorChallenges/`, in the byte order of the file names, and skips names that start with a dot.
It fails when that directory is missing or has no such file.
The check also fails when no JSON file names one of the challenge modules as its `challenge_module`.
Every `*.lean` file directly in that directory is a challenge module, except vocabulary files, whose names end in `Model.lean`.
A new challenge therefore needs no edit to `formal/comparator_check.zig`.

## Run the check

```sh
zig build comparator
```

`zig build formal` runs the same check in the same step as the existing Lean 4 and Temporal Logic of Actions checks.
In both modes, the check builds the challenge module and the solution module of each challenge with `lake build` before it checks that challenge.

Install `comparator`, `landrun` and `lean4export` on `PATH` to use Comparator.
Lean 4.34.1 is the pinned toolchain, so use the standalone Comparator.
`COMPARATOR` names another Comparator binary.

The same check by hand, from `formal/`:

```sh
lake build
lake env comparator ComparatorChallenges/EnvUndo.json
```

## Fallback

`formal/comparator_check.zig` uses its fallback when `comparator` is absent from `PATH`.
The fallback exports each challenged theorem from the challenge module and from the solution module with `formal/ExportStatement.lean`.
The export lists the theorem's type, the declarations that type uses, and the axioms Lean 4 used for that theorem.
The fallback compares the two statements line by line and refuses any axiom outside the permitted list.
The exports are written to `.zig-cache/comparator-fallback/`.

`zig build comparator -Dcomparator-mode=fallback` forces the fallback.
`zig build comparator -Dcomparator-mode=comparator` requires `comparator` on `PATH`.

The fallback trusts the Lean kernel that built the solution.
Comparator is the stronger check and is used whenever it is installed.

## Shared checker

`formal/comparator_check.zig` is an unchanged copy of the canonical `formal/comparator_check.zig` in [zig-common](https://github.com/stackhands/zig-common/blob/develop/formal/comparator_check.zig).
`formal/comparator_check.sha256` records the SHA-256 of that file and the zig-common commit it was copied from.
Change the checker in zig-common first, then copy it here and update `formal/comparator_check.sha256`.

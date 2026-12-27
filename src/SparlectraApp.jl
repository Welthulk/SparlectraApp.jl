# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright 2023-2026 Udo Schmitz
# file: src/SparlectraApp.jl
# purpose: the application layer of Sparlectra: the GUI-ready service API
#          (run_sparlectra_api, the local PowerFlow service with its run
#          index and artifacts), the loopback Web UI, the operation log and
#          the sysimage build. It sits on the Sparlectra library and is what
#          start_webui.jl, the launcher and a GUI integration load; a
#          library session (scripts, notebooks, the solver tests) never
#          loads it, which keeps the library's precompile to the solver.
module SparlectraApp

using Sparlectra
# the format adapters (MATPOWER, DTF, PowSyBl, CGMES, PGM): their importers
# and configuration sections register with the core when the package loads
using SparlectraAdapters
# the batch studies and the line diagram renderer; SparlectraDiagram registers
# itself as the layout renderer when it is loaded
using SparlectraBatch
using SparlectraDiagram
# N-1, scenarios, the batches and the QSTS engine: the provisional submodule
# Sparlectra.Batch (the package SparlectraBatch from Sparlectra 2.1.0 on)
using Sparlectra.Batch
import Sparlectra.Batch: _contingency_weight_aliases, _outside_voltage_band, _qsts_chart_svg, _qsts_step_durations, _screening_unavailable_reason
using AnalyticLoadFlow
# KLU loads Sparlectra's KLU extension: the sparse LU of power mode (0.30.1)
# for the service and the Web UI; the library itself stays KLU-free
using KLU
using Dates
# HTTP for the update check of the Info panel (a standard library the
# library already loads for its case downloads)
import Downloads
using Logging
using Markdown  # Web UI artifact viewer renders Markdown reports
using Printf
using Random
using SHA
using Sockets
using TOML
using UUIDs
using ZipArchives
using LinearAlgebra
using SparseArrays

# the application package directory: the checkout or installed copy that holds
# start_webui.jl and tools/; the sysimage tooling and the launcher agree on it.
# The library is found through the environment (pkgdir(Sparlectra)), never
# through this folder
const SPARLECTRA_APP_ROOT = normpath(joinpath(@__DIR__, ".."))

# the version of this package; the update check compares it with the latest
# release of SparlectraApp.jl
app_version()::VersionNumber = something(pkgversion(@__MODULE__), v"0.0.0")

# Internals of the library the application layer reads or extends. They are
# imported by name so that the boundary stays visible: a name missing here
# fails at load time, never at the first click.
import Sparlectra:
  # documents and solved islands kept between two runs of a case (api/switch_memory.jl)
  DocumentCache, IslandMemory, with_document_cache, with_island_memory,
  # the typed readers of a configuration section (the webui section of this package)
  _as_bool_cfg, _as_int_cfg, _as_optional_int_cfg, _as_string_cfg, _as_symbol_cfg, _merged_section, _raw_get, _config_id_list,
  _validate_allowed_symbol, _validate_nonnegative, _validate_positive,
  _flatten_config_values!, _qlimit_solver_kwargs, _sigma_table_type, qlimit_pv_to_pq_event_count, EnergyConsumer, ExternalNetworkInjection,
  IaMeas, ImagMeas, Isolated, LinearShuntCompensator, Load, PQ,
  PV, PflowMeas, PinjMeas, QflowMeas, QinjMeas, ShuntQMeas,
  VmMeas, VaMeas, Slack, SynchronousMachine, _cached_control_label, _read_measurement_file!,
  _import_measurement_table, _measurement_table_number, MEASUREMENT_SET_NO_TIMESTAMP, _measurement_set_label, _select_measurement_set, _is_measurement_csv_v1,
  MEASUREMENT_CSV_V1_REMOVED, MEASUREMENT_TABLE_VERSION_LINE, _se_start_state, _set_measurement_active, _copy_tap_position!, SENotObservableError,
  SENoActiveMeasurementsError, _se_range_check, _se_range_check_lines, _se_tap_fallback_result, _se_writeback_snapshot, _se_writeback_restore!,
  _se_tap_fallback_line1, _se_tap_fallback_line2, _se_start_ladder_line, _tap_notice_text, _tap_out_of_range_line, _se_tap_run2_reason,
  ACTIVE_SPARLECTRA_CONFIG, BusPowerComponents, CONTINGENCY_EVENT_KINDS, CONTINGENCY_PAIR_RULE_VALUES, CONTINGENCY_SCREENING_MODE_VALUES, CsvFormatRuntime,
  DEFAULT_SPARLECTRA_CONFIG_PATH, DISTRIBUTED_SLACK_P_MODE_VALUES, EXTERNAL_GRID_SOURCE_VALUES, ImportedCase, MATPOWER_BUS_SHUNT_MODEL_VALUES, OUTPUT_DETAILED_RESULT_CSV_EXPORTER_VALUES,
  OUTPUT_LOGFILE_RESULTS_VALUES, POWERFLOW_LINEAR_SOLVER_VALUES, APSLF_PRECISION_VALUES, COMPUTE_BACKEND_MODE_VALUES, GPU_PRECISION_VALUES, POWERFLOW_NEWTON_UPDATE_VALUES,
  POWER_MODE_LU_VALUES, DEFAULT_POWER_MODE_LU, DEFAULT_JACOBIAN_REUSE, DEFAULT_JACOBIAN_REUSE_MIN_REDUCTION, DEFAULT_JACOBIAN_REUSE_MAX_STEPS, DEFAULT_JACOBIAN_FIXED_PATTERN,
  DEFAULT_JACOBIAN_FIXED_PATTERN_MIN_BUSES, JACOBIAN_FIXED_PATTERN_VALUES, POWERFLOW_SOLVER_VALUES, POWERFLOW_START_ANGLE_MODE_VALUES, POWERFLOW_START_VOLTAGE_MODE_VALUES, PowerFlowAborted,
  QLIMIT_GUARD_NARROW_RANGE_MODE_VALUES, QLIMIT_GUARD_VIOLATION_MODE_VALUES, QLIMIT_GUARD_ZERO_RANGE_MODE_VALUES, QLIMIT_START_MODE_VALUES, SESigmaLevel, SPARLECTRA_ROOT,
  SparlectraVersion, TRANSFORMER_TAP_CHANGER_MODEL_VALUES, TRUST_REGION_STEP_MODE_VALUES, WRONG_BRANCH_DETECTION_VALUES, ZERO_INJECTION_SIGMA, _DETAILED_CSV_DIRECT_THRESHOLD_BUSES_DEFAULT,
  _NO_BUS_CONTROL_FLAGS, _SE_DENSE_LINALG_MAX_N, _add_missing_zero_injections!, apply_config_net_parameters!, _apply_external_grid_config!, _branch_anomaly_diagnostics,
  _branch_kind_name, branch_terminal_state, _bus_control_flag_cache, _bus_mrid, bus_name_by_idx, _bus_power_component_cache,
  _bus_power_components, _bus_voltage_setpoints_from_prosumers, _capture_initial_residual_rows!, _case_has_tap_changers, _column_normalized, _condition_report_line,
  _condition_verdict, _config_file_hash, _config_resolve_reason, _config_source_report, _config_with_request_csv_format, _controller_counts,
  _copy_powerflow_with, _criticality_wii_tolerance, _csv_field, _declared_slack_feeder, _decoupled_deficit, _default0,
  _case_format_conflict, detect_case_format, _detect_yaml_duplicate_keys, _dotted_config_delete!, _dotted_config_set!, _dotted_config_value,
  _duplicate_measured_quantities, effective_bus_name, effective_tap_changers, _format_branch_anomaly_rows, _format_csv_number, _format_top_mismatch_rows,
  _hvdc_link_flow_rows, _is_machine_transformer, _islandwise_apslf_diagnosis, _islandwise_failure_message, _jacobian_condest, _load_and_validate_config,
  _load_api_config, machine_controllers, _measurement_decoupled_models, _measurement_table_comment_ids, _measurement_table_from_measurements, _measurement_table_without_version,
  _merge_config_overrides, _original_branch_name, _original_bus_name, _print_qlimit_active_set_summary, _record_run_start_overrides!, _rectangular_mismatch_diagnostics,
  _residual_diagnostics, _resolve_detailed_csv_format, _run_sparlectra, _sc_source_data_state, _sc_status_line, _scf_case_frequency,
  _scf_measurement_provenance, _scf_series_read_entries, _scf_source_reference, _se_config_with, _shunt_controllers, _parse_sigma_by_voltage_level,
  _sigma_level_key, _apply_sigma_levels_to_generated, _round_measurement_to_resolution, _sigma_level_summary, _sigma_max, _solver_elapsed_from_profile,
  _sparlectra_config_with, _struct_with, _tap_apply_position!, _tap_config_off, tap_controllers, find_trafo_branch, tap_changer_positions, unit_setpoints, branch_parameters, _tap_deviation_changer,
  _tap_exclusion_map, _tap_exclusions, _tap_fixed_position, _tap_release_mode, tap_s_from_branch, _tap_scale,
  _tap_stamp_end_steps!, _tap_voltage_target_by_bus, _transformer_mrids, _weak_at_estimate, _write_auto_mode_decision_log, _write_namedtuple_csv,
  _yaml_dict_text, _yaml_key_text, _zero_injection_constraint, auto_pf_record, case_config_path, control_status,
  format_tolerance_physical, import_case, load_case_config, nominal_frequency_line, nominal_frequency_source, case_import_options_type,
  rectangular_pf_status, resolve_config, result_csv_format, scf_case_units, scf_json_parse, snapshotPVQLimits!,
  sparlectra_arm_abort_token!, sparlectra_disarm_abort_token!, scf_json_string, write_case_config, write_csv_row_direct!, write_result_csv
# names of the format adapters (SparlectraAdapters since Sparlectra 2.0.0)
import SparlectraAdapters:
  MatpowerIO, FetchMatpowerCase, CGMES_HVDC_MODE_VALUES, CGMES_AREA_SOURCE_VALUES, CGMES_START_VALUES_VALUES, POWSYBL_HVDC_MODE_VALUES,
  POWSYBL_REMOTE_REGULATION_VALUES, MATPOWER_AUTO_PROFILE_VALUES, MATPOWER_COMPARE_VOLTAGE_REFERENCE_VALUES, MATPOWER_DCLINE_MODE_VALUES, MATPOWER_PV_VOLTAGE_SOURCE_VALUES, MATPOWER_RATIO_VALUES,
  MATPOWER_SHIFT_UNIT_VALUES, _cgmes_delivery_paths, _measurement_key_index, comment, matpower_import_auto_profile, write_matpower_import_auto_profile

# --- service layer: run services and their metadata and artifact plumbing
# the webui section of the configuration (registered with the core in __init__)
include("config/webui_config.jl")
include("api/api_types.jl")
include("api/serialization.jl")
include("api/artifacts.jl")
include("api/run_metadata.jl")
include("api/cgmes_import_report.jl")
include("api/cgmes_state_profiles.jl")
include("api/run_warmup.jl")
include("api/switch_memory.jl")
include("api/run_api.jl")
include("api/powerflow_service.jl")
include("api/run_short_circuit_service.jl")
include("api/run_import_analysis_service.jl")
include("api/run_contingency_service.jl")
include("api/run_qsts_service.jl")
include("api/run_state_estimation_service.jl")
include("api/se_measurement_generator.jl")

# --- the loopback Web UI and the sysimage build
include("webui/webui.jl")
include("sysimage_builder.jl")

# one export per line: the list stays readable, and every parser (the
# editor's included) agrees on where a statement ends
export run_sparlectra_api  # Stable non-interactive backend contract for GUI/API integrations.
export run_fixed_reference_self_check  # Evaluate mismatch at a case's own stored VM/VA, no corrective Newton step.
export SparlectraApiResult  # Structured API run status, numerical metadata, and artifacts.
export SparlectraApiArtifact  # Explicit metadata for generated API artifacts.
export collect_sparlectra_api_artifacts  # Discover generated files without filename assumptions.
export POWERFLOW_RUN_INDEX_FILENAME  # Persistent local PowerFlow run-index filename.
export start_powerflow_run  # Start and persist a local PowerFlow service run.
export load_powerflow_run_index  # Load the persistent run index from an output root.
export list_powerflow_runs  # List indexed runs and their disk availability.
export refresh_powerflow_run_registry!  # Recover the in-process registry from disk.
export delete_powerflow_run  # Safely delete one registered run beneath an output root.
export delete_all_powerflow_runs  # Safely delete all registered runs beneath an output root.
export get_powerflow_result  # Look up serialized run metadata by run ID.
export list_powerflow_artifacts  # List run artifacts by run ID.
export resolve_powerflow_artifact  # Safely resolve a run artifact by metadata name.
export default_webui_output_root  # Return the user-writable default Web UI output directory.
export default_webui_config_path  # Return the provisioned Web UI configuration path.
export default_webui_case_cache_dir  # Return the user-writable Web UI case cache.
export default_webui_operation_log_path  # Return the user-writable Web UI operation-log path.
export start_sparlectra_webui  # Start the PowerFlow Web UI, local or in remote mode.
export webui_connection_info  # How a running Web UI is reached (host, port, mode, URL, SSH tunnel).
export buildSysimage  # One-call sysimage build (10-20 min, see docstring).
export to_dict  # Convert API results and artifacts to dictionaries.
export to_namedtuple  # Convert API results to named tuples.
export to_json  # Serialize API results as JSON.
export to_yaml  # Serialize API results as YAML.

# the webui section of the configuration belongs to the App since 2.0.0
_register_webui_section!() = Sparlectra.register_config_section!(:webui, WebUIConfig, "webui")

function __init__()
  _register_webui_section!()
  return nothing
end

include("precompile.jl")

end # module SparlectraApp

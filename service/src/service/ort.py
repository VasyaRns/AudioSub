def cpu_session_options(*, intra_op_threads: int, inter_op_threads: int = 1, spin_us: int = 0):
    """spin_us=0 выключает spin-wait: иначе потоки ORT крутятся между короткими вызовами.

    Положительное значение — сколько микросекунд крутиться, потом сон. ONNX Runtime 1.27
    знает `session.intra_op.spin_duration_us`; в строках библиотеки типичный диапазон 500–2000.
    """

    import onnxruntime as rt

    options = rt.SessionOptions()
    options.intra_op_num_threads = intra_op_threads
    options.inter_op_num_threads = inter_op_threads
    options.execution_mode = rt.ExecutionMode.ORT_SEQUENTIAL
    if spin_us <= 0:
        options.add_session_config_entry("session.intra_op.allow_spinning", "0")
    else:
        options.add_session_config_entry("session.intra_op.allow_spinning", "1")
        options.add_session_config_entry("session.intra_op.spin_duration_us", str(int(spin_us)))
    return options

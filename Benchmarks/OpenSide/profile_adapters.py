"""Insert scoped timers into SHA-verified adapter copies used by the benchmark."""


def instrument_adapter(relative: str, source: str) -> str:
    def replace(before: str, after: str) -> None:
        nonlocal source
        if source.count(before) != 1:
            raise ValueError(f"{relative}: unsupported profiling boundary {before!r}")
        source = source.replace(before, after)

    def time_expression(stage: str, expression: str) -> None:
        prefix = "try " if expression.startswith("try ") else ""
        replace(expression, f"{prefix}InferenceProfile.measure({stage}) {{ {expression} }}")

    def time_function(stage: str, first_statement: str) -> None:
        replace(first_statement, "let profileStart = InferenceProfile.now\n"
                f"        defer {{ InferenceProfile.finish({stage}, since: profileStart) }}\n"
                f"        {first_statement}")

    if relative == "Integration/R2Detectors.swift":
        # The two detector predictions precede joint decoding. Charge each model's
        # tensor, provider, output head and decode to its own processing total.
        time_expression(".hitterProcessing", "try predict(hitterGeometry.tensor(rgb: rgb), isBat: false)")
        time_expression(".batProcessing", "try predict(batGeometry.tensor(rgb: rgb), isBat: true)")
        time_expression("isBat ? .batInference : .hitterInference",
                        "try (isBat ? batDetector : locator).prediction(from: features)")
        time_expression(".hitterProcessing", "try R2Head(hitter, channels: 56, count: 8400)")
        time_expression(".batProcessing", "try R2Head(bat, channels: 11, count: 12096)")
        time_expression(".hitterProcessing", "selectedHitter(body, hitterGeometry)")
        time_expression(".batProcessing", "decodeBat(batHead, batGeometry)")
    elif relative == "Integration/RTMPoseBody.swift":
        time_function(".bodyProcessing", "let crop = try Self.prepare(")
        time_expression(".bodyInference", "try model.prediction(from: input)")
    elif relative == "Redshift/Integration/HittingEndpoints.swift":
        time_function(".redshiftProcessing", "let t = xy.count")
        time_expression(".redshiftModelLoad", "try MLModel(contentsOf: compiledModelURL, configuration: configuration)")
        time_expression(".redshiftInference", "try model.prediction(from: provider)")
    elif relative == "Redshift/Integration/PhoneSwingGrid.swift":
        time_function(".gridResample", "guard time.count >= 2,")
    return source

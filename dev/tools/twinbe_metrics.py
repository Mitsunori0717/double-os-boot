"""Offline TwinBE timing evidence for one predeclared acquisition window.

Input (UTF-8 CSV) is in capture order. Assign seq at scheduling time starting
at zero, before acquisition. Never renumber after a loss. All times are integer
nanoseconds on the same monotonic clock. The exit status covers the proposed
numeric limits only; it cannot certify the load, topology or clock source.
"""
import argparse
import csv
import hashlib
import heapq
import json
import sys
from array import array
from pathlib import Path


def read_samples(source, slots):
    # Compact per-slot storage also handles out-of-order captures. Retain the
    # first real observation, even when a duplicate would look more favorable.
    times = array("q", [-1]) * slots
    duplicates = array("I", [0]) * slots
    interpolated = array("I", [0]) * slots
    reordered = bytearray(slots)
    digest = hashlib.sha256()
    high = -1

    def lines(stream):
        for i, raw in enumerate(stream):
            digest.update(raw)
            yield raw.decode("utf-8" if i else "utf-8-sig")

    with source.open("rb") as stream:
        reader = csv.reader(lines(stream), strict=True)
        if next(reader, None) != ["seq", "acquired_ns", "kind"]:
            raise ValueError("expected CSV header seq,acquired_ns,kind")
        for row in reader:
            if len(row) != 3 or not row[0].isascii() or not row[0].isdecimal():
                raise ValueError(f"line {reader.line_num}: invalid row or seq")
            seq, stamp, kind = int(row[0]), row[1], row[2]
            if seq >= slots or kind not in ("real", "interpolated"):
                raise ValueError(f"line {reader.line_num}: invalid seq or kind")
            if (stamp or kind == "real") and not (stamp.isascii() and stamp.isdecimal()):
                raise ValueError(f"line {reader.line_num}: invalid acquired_ns")
            if kind == "interpolated":
                interpolated[seq] += 1
            elif times[seq] >= 0:
                duplicates[seq] += 1
            else:
                times[seq] = int(stamp)
                reordered[seq] = seq < high
                high = max(high, seq)
    return times, duplicates, interpolated, reordered, digest.hexdigest()


def measure(source, start_ns, period_ns, slots, output):
    if start_ns < 0 or period_ns <= 0 or slots < 2:
        raise ValueError("need start_ns >= 0, period_ns > 0 and slots >= 2")
    if output.exists():
        raise FileExistsError(f"refusing to overwrite {output}")
    times, duplicates, interpolated, reordered, digest = read_samples(source, slots)
    output.mkdir(parents=True, exist_ok=False)
    missing = early = clock_errors = pairs = total = 0
    prev_seq = prev_time = minimum = None
    maxima = {}
    tail = []

    def observe(key, value, seq):
        if value is not None and (key not in maxima or value > maxima[key]["ns"]):
            maxima[key] = {"ns": value, "seq": seq}

    with (output / "slots.csv").open("x", encoding="utf-8", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(["seq", "due_ns", "acquired_ns", "status", "duplicates",
                         "interpolated", "reordered", "delay_ns", "prev_real_seq",
                         "gap_ns", "period_ns", "abs_jitter_ns"])
        for seq, stamp in enumerate(times):
            due = start_ns + seq * period_ns
            info = [duplicates[seq], interpolated[seq], reordered[seq]]
            if stamp < 0:
                missing += 1
                writer.writerow([seq, due, None, "missing", *info, None, None, None, None, None])
                continue
            delay = stamp - due
            observe("max_positive_delay", max(0, delay), seq)
            early += delay < 0
            gap = interval = jitter = None
            if prev_time is not None:
                gap = stamp - prev_time
                if gap <= 0:
                    clock_errors += 1
                else:
                    observe("max_real_gap", gap, seq)
                    if prev_seq + 1 == seq:
                        interval = gap
                        minimum = gap if minimum is None else min(minimum, gap)
                        observe("max_period", gap, seq)
                        total += gap
                        pairs += 1
                        jitter = abs(gap - period_ns)
                        observe("max_abs_jitter", jitter, seq)
                        # Only the top 0.1% plus one can contain the nearest rank.
                        heapq.heappush(tail, jitter)
                        if len(tail) > (slots - 1) // 1000 + 1:
                            heapq.heappop(tail)
                    else:
                        observe("max_gap_across_loss", gap, seq)
            writer.writerow([seq, due, stamp, "real", *info, delay, prev_seq,
                             gap, interval, jitter])
            prev_seq, prev_time = seq, stamp

    # ceil(0.999*n) from the bottom = index floor(n/1000) from the top.
    p999 = sorted(tail, reverse=True)[pairs // 1000] if pairs else None
    counts = {"missing": missing, "duplicates": sum(duplicates), "reordered": sum(reordered),
              "non_increasing_clock": clock_errors, "early": early}
    # Use integer cross-products: rounding the mean or percentile can flip a verdict.
    checks = {
        "complete_and_ordered": not any(counts.values()) and pairs == slots - 1,
        "mean_period": pairs > 0 and abs(total - pairs * period_ns) * 1000 <= pairs * period_ns,
        "max_positive_delay": "max_positive_delay" in maxima
        and maxima["max_positive_delay"]["ns"] * 20 <= period_ns,
        "p999_abs_jitter": p999 is not None and p999 * 100 <= period_ns,
        "max_abs_jitter": pairs > 0 and maxima["max_abs_jitter"]["ns"] * 20 <= period_ns,
    }
    result = {
        "source_sha256": digest, "start_ns": start_ns, "period_ns": period_ns,
        "slots": slots, "real_slots": slots - missing, "interpolated": sum(interpolated),
        **counts, "missing_rate": missing / slots, "adjacent_pairs": pairs,
        "mean_period_ns": total / pairs if pairs else None, "min_period_ns": minimum,
        "p999_abs_jitter_ns": p999,
        "maxima": {k: maxima.get(k) for k in ("max_period", "max_positive_delay",
                                               "max_abs_jitter", "max_real_gap",
                                               "max_gap_across_loss")},
        "checks": checks, "numeric_pass": all(checks.values()),
    }
    with (output / "summary.json").open("x", encoding="utf-8") as stream:
        json.dump(result, stream, indent=2, allow_nan=False)
        stream.write("\n")
    return result


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("csv", type=Path)
    parser.add_argument("--start-ns", type=int, required=True)
    parser.add_argument("--period-ns", type=int, required=True)
    parser.add_argument("--slots", type=int, required=True)
    parser.add_argument("--output", type=Path, required=True, help="new evidence directory")
    args = parser.parse_args(argv)
    try:
        result = measure(args.csv, args.start_ns, args.period_ns, args.slots, args.output)
    except (ValueError, OverflowError, OSError, csv.Error, MemoryError) as exc:
        print(f"Cannot calculate metrics: {exc}", file=sys.stderr)
        return 2
    print(json.dumps(result, indent=2))
    return 0 if result["numeric_pass"] else 1


if __name__ == "__main__":
    sys.exit(main())

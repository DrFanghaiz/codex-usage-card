using System;
using System.Collections.Generic;
using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Web.Script.Serialization;

internal static partial class CodexNativeQuotaPatch
{
    private static JavaScriptSerializer Json { get { return new JavaScriptSerializer { MaxJsonLength = 16 * 1024 * 1024 }; } }

    #region Value readers
    private static string StringValue(Dictionary<string, object> values, string key)
    {
        return values.ContainsKey(key) && values[key] != null ? Convert.ToString(values[key]) : "";
    }

    // A weekly allowance can restart before its advertised deadline.
    private static bool IsWeeklyProgressReset(double previous, double current)
    {
        return current < previous && (current == 0 || (previous - current >= 20 && current <= 10));
    }

    // A drop to zero establishes a reset, but its inverse is ordinary progress.
    // During clock skew guard only a return to the old reading or a large jump.
    private static bool IsWeeklyProgressReplay(double before, double after, double candidate)
    {
        return candidate > after && (candidate == before || candidate - after >= 20);
    }

    private enum WeeklySampleStatus
    {
        Expired,
        Confirmed,
        ResolvedDrift,
        Pending,
        Conflict
    }

    private enum WeeklyTransitionKind
    {
        None,
        Initial,
        WeeklyReset,
        EarlyReset,
        InCycleReset
    }

    private struct WeeklyObservation
    {
        public long UtcTicks;
        public double AtSec;
        public double Used;
        public double Reset;
        public double[] AltResets;
        public bool IsPeer;
        public bool Official;
        public bool SameTimeConflict;
    }

    private struct WeeklyClassification
    {
        public WeeklySampleStatus Status;
        public WeeklyTransitionKind Transition;
        public int CycleId;
        public double ConfirmedReset;
        public double EffectiveUsed;
        public bool CounterDecreased;
    }

    // Unified weekly cycle state machine shared by RecentUsage, Billing.Resolve and calibration.
    // Anchors each cycle to its confirmed reset deadline without adjacent chaining; isolated drifts
    // and unconfirmed tail shifts stay pending until confirmed or resolved by continuous surrounding samples.
    private static class WeeklyCycleEngine
    {
        private static bool PickMatchingReset(double[] alts, double target, out double matched)
        {
            matched = 0;
            if (alts == null) return false;
            for (int i = 0; i < alts.Length; i++)
            {
                if (Math.Abs(alts[i] - target) <= 1) { matched = alts[i]; return true; }
            }
            return false;
        }

        public static WeeklyClassification[] Analyze(IList<WeeklyObservation> items)
        {
            var results = new WeeklyClassification[items.Count];
            bool hasConfirmed = false;
            int cycleId = -1;
            int firstConfirmedIdx = -1;
            double confirmedReset = 0;
            double confirmedUsed = Double.NaN;
            bool confirmedFromLocal = false;
            int confirmedCount = 0;
            double officialUsed = Double.NaN;
            double beforeResetUsed = Double.NaN;
            long resetSkewUntil = 0;

            var pending = new List<int>();
            double pendingReset = 0;
            double pendingFirstAt = 0;
            double pendingLastUsed = Double.NaN;
            bool pendingHasLocal = false;

            Action<WeeklySampleStatus, int, double> markPending = (status, targetCycle, targetReset) => {
                for (int k = 0; k < pending.Count; k++)
                {
                    int idx = pending[k];
                    results[idx] = new WeeklyClassification {
                        Status = status,
                        Transition = WeeklyTransitionKind.None,
                        CycleId = targetCycle,
                        ConfirmedReset = targetReset,
                        EffectiveUsed = items[idx].Used
                    };
                }
                pending.Clear();
            };

            Action<int, WeeklyObservation, WeeklyTransitionKind, double, double> startCycle = (idx, obs, transition, newReset, prevUsed) => {
                cycleId++;
                hasConfirmed = true;
                firstConfirmedIdx = idx;
                confirmedReset = newReset;
                confirmedUsed = obs.Used;
                confirmedFromLocal = !obs.IsPeer;
                confirmedCount = 1;
                if (transition != WeeklyTransitionKind.Initial)
                {
                    beforeResetUsed = prevUsed;
                    resetSkewUntil = obs.UtcTicks + 300 * TimeSpan.TicksPerSecond;
                }
                officialUsed = obs.Official ? obs.Used : Double.NaN;
                results[idx] = new WeeklyClassification {
                    Status = WeeklySampleStatus.Confirmed,
                    Transition = transition,
                    CycleId = cycleId,
                    ConfirmedReset = confirmedReset,
                    EffectiveUsed = obs.Used
                };
            };

            for (int i = 0; i < items.Count; i++)
            {
                var item = items[i];
                if (item.Reset <= item.AtSec && (item.AltResets == null || item.AltResets.Length == 0))
                {
                    if (pending.Count > 0) markPending(WeeklySampleStatus.Pending, cycleId, confirmedReset);
                    results[i] = new WeeklyClassification {
                        Status = WeeklySampleStatus.Expired,
                        CycleId = -1,
                        ConfirmedReset = hasConfirmed ? confirmedReset : 0,
                        EffectiveUsed = item.Used
                    };
                    continue;
                }

                if (item.SameTimeConflict)
                {
                    if (hasConfirmed && confirmedReset <= item.AtSec) hasConfirmed = false;
                    if (pending.Count > 0) markPending(WeeklySampleStatus.Conflict, hasConfirmed ? cycleId : -1, hasConfirmed ? confirmedReset : 0);
                    results[i] = new WeeklyClassification {
                        Status = WeeklySampleStatus.Conflict,
                        CycleId = hasConfirmed ? cycleId : -1,
                        ConfirmedReset = hasConfirmed ? confirmedReset : 0,
                        EffectiveUsed = item.Used
                    };
                    continue;
                }

                double itemReset = item.Reset;
                if (item.AltResets != null && item.AltResets.Length > 0)
                {
                    double matched;
                    if (hasConfirmed && confirmedReset > item.AtSec && PickMatchingReset(item.AltResets, confirmedReset, out matched))
                        itemReset = matched;
                    else
                    {
                        if (hasConfirmed && confirmedReset <= item.AtSec) hasConfirmed = false;
                        if (pending.Count > 0) markPending(WeeklySampleStatus.Conflict, hasConfirmed ? cycleId : -1, hasConfirmed ? confirmedReset : 0);
                        results[i] = new WeeklyClassification {
                            Status = WeeklySampleStatus.Conflict,
                            CycleId = hasConfirmed ? cycleId : -1,
                            ConfirmedReset = hasConfirmed ? confirmedReset : 0,
                            EffectiveUsed = item.Used
                        };
                        continue;
                    }
                }

                if (!hasConfirmed)
                {
                    startCycle(i, item, WeeklyTransitionKind.Initial, itemReset, Double.NaN);
                    continue;
                }

                if (confirmedReset <= item.AtSec)
                {
                    if (pending.Count > 0) markPending(WeeklySampleStatus.Pending, cycleId, confirmedReset);
                    startCycle(i, item, WeeklyTransitionKind.WeeklyReset, itemReset, confirmedUsed);
                    continue;
                }

                double effectiveUsed = item.Used;
                if (item.UtcTicks < resetSkewUntil && !item.Official && Math.Abs(itemReset - confirmedReset) <= 1 &&
                    !Double.IsNaN(beforeResetUsed) && !Double.IsNaN(officialUsed) &&
                    IsWeeklyProgressReplay(beforeResetUsed, officialUsed, item.Used))
                {
                    effectiveUsed = confirmedUsed;
                }

                if (Math.Abs(itemReset - confirmedReset) <= 1)
                {
                    bool midCycle = IsWeeklyProgressReset(confirmedUsed, effectiveUsed) ||
                        (item.Official && !Double.IsNaN(officialUsed) && IsWeeklyProgressReset(officialUsed, effectiveUsed));
                    if (pending.Count > 0)
                    {
                        if (midCycle)
                        {
                            markPending(WeeklySampleStatus.Conflict, cycleId, confirmedReset);
                            startCycle(i, item, WeeklyTransitionKind.InCycleReset, confirmedReset, confirmedUsed);
                            continue;
                        }
                        bool continuous = effectiveUsed >= confirmedUsed;
                        if (continuous)
                        {
                            double prevU = confirmedUsed;
                            for (int k = 0; k < pending.Count; k++)
                            {
                                double pu = items[pending[k]].Used;
                                if (pu < prevU || pu > effectiveUsed) { continuous = false; break; }
                                prevU = pu;
                            }
                        }
                        markPending(continuous ? WeeklySampleStatus.ResolvedDrift : WeeklySampleStatus.Conflict, cycleId, confirmedReset);
                    }
                    else if (midCycle)
                    {
                        startCycle(i, item, WeeklyTransitionKind.InCycleReset, confirmedReset, confirmedUsed);
                        continue;
                    }

                    bool decreased = effectiveUsed < confirmedUsed;
                    confirmedUsed = effectiveUsed;
                    if (!item.IsPeer) confirmedFromLocal = true;
                    confirmedCount++;
                    if (item.Official)
                    {
                        officialUsed = effectiveUsed;
                        if (item.UtcTicks <= resetSkewUntil && effectiveUsed <= 10)
                            resetSkewUntil = item.UtcTicks + 300 * TimeSpan.TicksPerSecond;
                    }
                    results[i] = new WeeklyClassification {
                        Status = WeeklySampleStatus.Confirmed,
                        Transition = WeeklyTransitionKind.None,
                        CycleId = cycleId,
                        ConfirmedReset = confirmedReset,
                        EffectiveUsed = effectiveUsed,
                        CounterDecreased = decreased
                    };
                    continue;
                }

                // Changed deadlines are candidates. Compare to one fixed deadline,
                // never confirm a chain of adjacent one-second changes.
                if (pending.Count > 0 && itemReset != pendingReset)
                    markPending(WeeklySampleStatus.Conflict, cycleId, confirmedReset);

                bool progressReset = IsWeeklyProgressReset(confirmedUsed, item.Used) ||
                    (pending.Count > 0 && IsWeeklyProgressReset(pendingLastUsed, item.Used)) ||
                    (item.Official && !Double.IsNaN(officialUsed) && IsWeeklyProgressReset(officialUsed, item.Used));
                if (progressReset && (!item.IsPeer || !confirmedFromLocal))
                {
                    markPending(WeeklySampleStatus.Conflict, cycleId, confirmedReset);
                    // A drop confirms the new progress, not necessarily a new deadline.
                    // If the next reading continues from the low at the old deadline,
                    // this was a reset card with one offset reading.
                    if (i + 1 < items.Count)
                    {
                        var next = items[i + 1];
                        if (!next.SameTimeConflict && next.AltResets == null &&
                            next.AtSec < confirmedReset && next.Reset > next.AtSec &&
                            Math.Abs(next.Reset - confirmedReset) <= 1 && next.Used >= item.Used &&
                            !IsWeeklyProgressReplay(confirmedUsed, item.Used, next.Used))
                        {
                            startCycle(i, item, WeeklyTransitionKind.InCycleReset, confirmedReset, confirmedUsed);
                            continue;
                        }
                    }
                    startCycle(i, item, WeeklyTransitionKind.EarlyReset, itemReset, confirmedUsed);
                    continue;
                }

                if (pending.Count == 0)
                {
                    pendingReset = itemReset;
                    pendingFirstAt = item.AtSec;
                    pendingHasLocal = false;
                }
                else if (item.AtSec > pendingFirstAt && (!confirmedFromLocal || pendingHasLocal || !item.IsPeer))
                {
                    int firstIdx = pending[0];
                    bool replacePeerLead = cycleId == 0 && confirmedCount == 1 && !confirmedFromLocal &&
                        (pendingHasLocal || !item.IsPeer) && !IsWeeklyProgressReset(confirmedUsed, items[firstIdx].Used);
                    // Repeated 100% readings carry no evidence of a fresh allowance.
                    // Two independently timed readings can establish a changed
                    // deadline when the counter actually advances under it.
                    if (replacePeerLead || item.Used > items[firstIdx].Used)
                    {
                        if (replacePeerLead)
                        {
                            results[firstConfirmedIdx].Status = WeeklySampleStatus.Conflict;
                            results[firstConfirmedIdx].CycleId = -1;
                            cycleId = -1;
                        }
                        startCycle(firstIdx, items[firstIdx], replacePeerLead ? WeeklyTransitionKind.Initial :
                            WeeklyTransitionKind.EarlyReset, pendingReset, confirmedUsed);
                        // Reclassify the rest under the newly confirmed anchor,
                        // including any counter corrections or stale replays.
                        pending.Clear();
                        i = firstIdx;
                        continue;
                    }
                }
                pending.Add(i);
                pendingLastUsed = item.Used;
                if (!item.IsPeer) pendingHasLocal = true;
                results[i] = new WeeklyClassification {
                    Status = WeeklySampleStatus.Pending,
                    CycleId = cycleId,
                    ConfirmedReset = confirmedReset,
                    EffectiveUsed = item.Used
                };
            }

            return results;
        }
    }

    private static string AccountFingerprint(string accountId)
    {
        using (var hash = SHA256.Create())
            return Convert.ToBase64String(hash.ComputeHash(Encoding.UTF8.GetBytes(
                Json.Serialize(new[] { "account", accountId }))));
    }

    private static bool NumberValue(Dictionary<string, object> values, string key, out double value)
    {
        value = 0;
        object raw;
        if (!values.TryGetValue(key, out raw) || !(raw is int || raw is long || raw is decimal || raw is double || raw is float)) return false;
        value = Convert.ToDouble(raw, CultureInfo.InvariantCulture);
        return !Double.IsNaN(value) && !Double.IsInfinity(value);
    }

    private static bool BooleanValue(Dictionary<string, object> values, string key, out bool value)
    {
        value = false;
        if (!values.ContainsKey(key) || !(values[key] is bool)) return false;
        value = (bool)values[key];
        return true;
    }
    #endregion
}

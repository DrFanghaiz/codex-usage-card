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

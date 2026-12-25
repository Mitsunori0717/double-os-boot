using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Management;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace EdgeBox {
    // Windows owns this shutdown. Only give the guest a head start before service shutdown.
    public sealed class SessionShutdown : NativeWindow {
        const int WM_ENDSESSION = 0x0016;
        const int WM_CLOSE = 0x0010;
        const int SM_SHUTTINGDOWN = 0x2000;
        const int RequestBudgetMs = 750;
        readonly Guid vmId;
        readonly string vmName;
        readonly string logPath;
        bool requested;

        [DllImport("user32.dll")]
        static extern int GetSystemMetrics(int index);
        [DllImport("user32.dll")]
        static extern bool PostMessage(IntPtr window, int message, IntPtr wParam, IntPtr lParam);

        SessionShutdown(Guid id, string name, string path) {
            vmId = id;
            vmName = name;
            logPath = path;
        }

        public static void Listen(Guid id, string name, string path, WaitHandle release) {
            if (id == Guid.Empty || String.IsNullOrWhiteSpace(name)) return;
            var window = new SessionShutdown(id, name, path);
            // Broadcasts reach an invisible top-level window, not a message-only window.
            window.CreateHandle(new CreateParams());
            RegisteredWaitHandle registration = null;
            try {
                IntPtr handle = window.Handle;
                registration = ThreadPool.RegisterWaitForSingleObject(release, delegate {
                    PostMessage(handle, WM_CLOSE, IntPtr.Zero, IntPtr.Zero);
                }, null, Timeout.Infinite, true);
                Application.Run();
            } finally {
                if (registration != null) registration.Unregister(null);
                window.DestroyHandle();
            }
        }

        internal static bool IsHostShutdown(IntPtr confirmed, IntPtr flags, bool shuttingDown) {
            // A zero lParam excludes logoff, Restart Manager and critical app termination.
            return confirmed != IntPtr.Zero && flags == IntPtr.Zero && shuttingDown;
        }

        protected override void WndProc(ref Message message) {
            if (message.Msg == WM_CLOSE) {
                Application.ExitThread();
                return;
            }
            if (message.Msg == WM_ENDSESSION && !requested &&
                IsHostShutdown(message.WParam, message.LParam, GetSystemMetrics(SM_SHUTTINGDOWN) != 0)) {
                requested = true;
                // Bound the handoff even if the management provider is already unavailable.
                var worker = new Thread(RequestShutdown) { IsBackground = true };
                worker.Start();
                worker.Join(RequestBudgetMs);
            }
            base.WndProc(ref message);
        }

        static ManagementObject Single(ManagementObjectCollection rows) {
            using (rows) {
                using (var iterator = rows.GetEnumerator()) {
                    if (!iterator.MoveNext()) return null;
                    var item = (ManagementObject)iterator.Current;
                    if (!iterator.MoveNext()) return item;
                    item.Dispose();
                    return null;
                }
            }
        }

        internal static bool MatchesPlan(Guid target, string expectedName, string id, string name,
                                         ushort state, ushort stopAction, ushort startAction) {
            Guid actual;
            // StartIfRunning must be left to Hyper-V so it remembers the running state.
            return Guid.TryParse(id, out actual) && actual == target &&
                String.Equals(name, expectedName, StringComparison.OrdinalIgnoreCase) &&
                state == 2 && stopAction == 4 && (startAction == 2 || startAction == 4);
        }

        void RequestShutdown() {
            var elapsed = Stopwatch.StartNew();
            bool accepted = false, alreadyOff = false;
            try {
                using (var query = new ManagementObjectSearcher(@"root\virtualization\v2",
                    "SELECT * FROM Msvm_ComputerSystem WHERE Name='" + vmId.ToString("D") + "'"))
                using (var vm = Single(query.Get())) {
                    if (vm == null) return;
                    ushort state = (ushort)vm["EnabledState"];
                    alreadyOff = state == 3;
                    if (state != 2) return;
                    using (var plan = Single(vm.GetRelated("Msvm_VirtualSystemSettingData",
                        "Msvm_SettingsDefineState", null, null, null, null, false, null))) {
                        if (plan == null || !MatchesPlan(vmId, vmName, (string)vm["Name"], (string)vm["ElementName"],
                            state, (ushort)plan["AutomaticShutdownAction"],
                            (ushort)plan["AutomaticStartupAction"])) return;
                    }
                    using (var service = Single(vm.GetRelated("Msvm_ShutdownComponent"))) {
                        if (service == null || (ushort)service["EnabledState"] != 2 ||
                            !String.Equals((string)service["SystemName"], (string)vm["Name"], StringComparison.OrdinalIgnoreCase)) return;
                        using (var args = service.GetMethodParameters("InitiateShutdown")) {
                            args["Force"] = false;
                            args["Reason"] = "Windows shutdown or restart";
                            if (elapsed.ElapsedMilliseconds >= RequestBudgetMs || GetSystemMetrics(SM_SHUTTINGDOWN) == 0) return;
                            using (var result = service.InvokeMethod("InitiateShutdown", args, null)) {
                                uint code = (uint)result["ReturnValue"];
                                accepted = code == 0 || code == 4096;
                            }
                        }
                    }
                }
            } catch (Exception) {
                // The normal Hyper-V automatic stop policy still applies.
            } finally {
                if (!alreadyOff) LogRequest(accepted);
            }
        }

        void LogRequest(bool accepted) {
            try {
                string status = accepted ? "正常終了を要求しました。" : "正常終了を標準処理に委ねます。";
                File.AppendAllText(logPath, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture) +
                    " Windows 終了確定: Edge Box の" + status + Environment.NewLine, Encoding.UTF8);
            } catch (Exception) { }
        }
    }
}

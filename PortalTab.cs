using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Automation;

namespace HfutCampus
{
    public static class PortalTab
    {
        private delegate bool WindowVisitor(IntPtr hwnd, IntPtr data);

        [DllImport("user32.dll")]
        private static extern bool EnumWindows(WindowVisitor visitor, IntPtr data);
        [DllImport("user32.dll")]
        private static extern bool IsWindowVisible(IntPtr hwnd);
        [DllImport("user32.dll")]
        private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);

        private static int checking;

        public static bool Matches(string address, string[] allowedPages)
        {
            if (String.IsNullOrWhiteSpace(address)) return false;
            string text = address.Trim();
            if (!text.Contains("://")) text = "http://" + text;
            Uri actual;
            if (!Uri.TryCreate(text, UriKind.Absolute, out actual) ||
                (actual.Scheme != "http" && actual.Scheme != "https") || actual.UserInfo.Length != 0)
                return false;

            foreach (string page in allowedPages)
            {
                Uri allowed;
                if (Uri.TryCreate(page, UriKind.Absolute, out allowed) &&
                    Uri.Compare(actual, allowed, UriComponents.SchemeAndServer, UriFormat.SafeUnescaped,
                        StringComparison.OrdinalIgnoreCase) == 0 &&
                    String.Equals(actual.AbsolutePath, allowed.AbsolutePath, StringComparison.Ordinal))
                    return true;
            }
            return false;
        }

        public static void QueueClose(string[] allowedPages, string tracePath)
        {
            if (Interlocked.CompareExchange(ref checking, 1, 0) != 0) return;
            var worker = new Thread(() =>
            {
                try
                {
                    for (int i = 0; i < 32; i++)
                    {
                        if (CloseMatchingTab(allowedPages, null))
                        {
                            WriteOutcome(tracePath, "PortalTabCloseRequested");
                            return;
                        }
                        if (i < 31) Thread.Sleep(500);
                    }
                    WriteOutcome(tracePath, "NoMatchingPortalTab");
                }
                catch (Exception) { WriteOutcome(tracePath, "PortalTabCheckFailed"); }
                finally { Interlocked.Exchange(ref checking, 0); }
            });
            worker.IsBackground = true;
            worker.SetApartmentState(ApartmentState.MTA);
            try { worker.Start(); }
            catch
            {
                Interlocked.Exchange(ref checking, 0);
                throw;
            }
        }

        private static void WriteOutcome(string path, string outcome)
        {
            try
            {
                // Store only the latest outcome and timestamp. No browser URLs or titles.
                File.WriteAllText(path, DateTime.UtcNow.ToString("o", CultureInfo.InvariantCulture) + " " + outcome);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        public static bool CloseMatchingTab(string[] allowedPages, int? onlyProcess)
        {
            bool requested = false;
            int session = Process.GetCurrentProcess().SessionId;
            EnumWindows((hwnd, ignored) =>
            {
                if (!IsWindowVisible(hwnd)) return true;
                uint pid;
                GetWindowThreadProcessId(hwnd, out pid);
                if (onlyProcess.HasValue && onlyProcess.Value != (int)pid) return true;
                try
                {
                    using (var process = Process.GetProcessById((int)pid))
                    {
                        if (process.SessionId != session ||
                            (process.ProcessName != "chrome" && process.ProcessName != "msedge")) return true;
                    }
                    if (CloseActivePortalTab(hwnd, allowedPages))
                    {
                        requested = true;
                        return false;
                    }
                }
                catch (ArgumentException) { }
                catch (InvalidOperationException) { }
                catch (COMException) { }
                catch (System.ComponentModel.Win32Exception) { }
                catch (UnauthorizedAccessException) { }
                return true;
            }, IntPtr.Zero);
            return requested;
        }

        private static bool CloseActivePortalTab(IntPtr hwnd, string[] allowedPages)
        {
            var window = AutomationElement.FromHandle(hwnd);
            var address = window.FindFirst(TreeScope.Descendants, new AndCondition(
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Edit),
                new OrCondition(
                    new PropertyCondition(AutomationElement.AutomationIdProperty, "addressEditBox"),
                    new PropertyCondition(AutomationElement.NameProperty, "Address and search bar"),
                    new PropertyCondition(AutomationElement.NameProperty, "\u5730\u5740\u548c\u641c\u7d22\u680f"))));
            if (address == null || address.Current.HasKeyboardFocus || !IsBrowserControl(address) ||
                !Matches(ReadAddress(address), allowedPages)) return false;

            var tabs = window.FindAll(TreeScope.Descendants,
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.TabItem));
            foreach (AutomationElement tab in tabs)
            {
                if (!IsSelected(tab) || !IsBrowserControl(tab)) continue;
                var close = tab.FindFirst(TreeScope.Descendants, new AndCondition(
                    new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button),
                    new OrCondition(
                        new PropertyCondition(AutomationElement.NameProperty, "Close"),
                        new PropertyCondition(AutomationElement.NameProperty, "Close tab"),
                        new PropertyCondition(AutomationElement.NameProperty, "\u5173\u95ed"),
                        new PropertyCondition(AutomationElement.NameProperty, "\u5173\u95ed\u6807\u7b7e\u9875"),
                        new PropertyCondition(AutomationElement.AutomationIdProperty, "CloseButton"))));
                object action;
                if (close == null || !close.Current.IsEnabled ||
                    !close.TryGetCurrentPattern(InvokePattern.Pattern, out action)) return false;

                // The selected tab and address may change during the UI Automation query.
                if (!IsSelected(tab) || address.Current.HasKeyboardFocus ||
                    !Matches(ReadAddress(address), allowedPages)) return false;
                ((InvokePattern)action).Invoke();
                return true;
            }
            return false;
        }

        private static string ReadAddress(AutomationElement address)
        {
            object value;
            return address.TryGetCurrentPattern(ValuePattern.Pattern, out value)
                ? ((ValuePattern)value).Current.Value : null;
        }

        private static bool IsSelected(AutomationElement tab)
        {
            object selection;
            return tab.TryGetCurrentPattern(SelectionItemPattern.Pattern, out selection) &&
                ((SelectionItemPattern)selection).Current.IsSelected;
        }

        private static bool IsBrowserControl(AutomationElement element)
        {
            for (var parent = TreeWalker.ControlViewWalker.GetParent(element); parent != null;
                parent = TreeWalker.ControlViewWalker.GetParent(parent))
            {
                var type = parent.Current.ControlType;
                if (type == ControlType.Document) return false;
                if (type == ControlType.Window) return true;
            }
            return false;
        }
    }
}

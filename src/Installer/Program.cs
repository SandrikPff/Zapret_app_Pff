using System;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Threading;
using System.Windows.Forms;

namespace ZapretAppPff.Installer
{
    internal static class Program
    {
        private const string Product = InstallationRegistration.Product;
        private const string PayloadName = "ZapretAppPff.Installation.zip";
        private const string AppMutex = @"Global\Zapret_app_Pff";
        private const string ExitEvent = @"Global\Zapret_app_Pff.Exit";

        [STAThread]
        private static int Main(string[] args)
        {
            var relaunchOnFailure = false;
            var automatic = args.Length > 0;
            var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            var root = Path.Combine(programFiles, Product);
            try
            {
                if (!Environment.Is64BitOperatingSystem)
                    throw new PlatformNotSupportedException("Требуется Windows 10 или 11 x64.");

                // Older app versions can launch setup from the directory it must replace.
                Directory.SetCurrentDirectory(programFiles);
                if (automatic)
                {
                    if (args.Length < 2 || args[0] != "--wait-pid" || !int.TryParse(args[1], out var pid) || pid <= 0)
                        throw new InvalidOperationException("Некорректные параметры обновления.");
                    Process previous;
                    try { previous = Process.GetProcessById(pid); }
                    catch (ArgumentException) { previous = null; }
                    using (previous)
                        if (previous != null && !previous.WaitForExit(30000))
                            throw new InvalidOperationException("Приложение не завершилось за 30 секунд.");
                    relaunchOnFailure = true;
                }

                using (var mutex = new Mutex(false, InstallationRegistration.SetupMutex))
                {
                    try
                    {
                        if (!mutex.WaitOne(TimeSpan.FromSeconds(25)))
                            throw new InvalidOperationException("Установщик уже запущен.");
                    }
                    catch (AbandonedMutexException) { }

                    try
                    {
                        Directory.CreateDirectory(root);
                        RejectLink(root);
                        var app = Path.Combine(root, "app");
                        RejectLink(app);
                        Install(root, app, ref relaunchOnFailure);
                        var executable = Path.Combine(app, Product + ".exe");
                        var maintenance = Path.Combine(root, InstallationRegistration.UninstallerName);
                        RejectLink(maintenance);
                        File.Copy(Path.Combine(app, InstallationRegistration.UninstallerName), maintenance, overwrite: true);
                        InstallationRegistration.Register(root, executable);
                        LaunchApp(app, args);
                    }
                    finally
                    {
                        mutex.ReleaseMutex();
                    }
                }
                return 0;
            }
            catch (Exception ex)
            {
                if (relaunchOnFailure)
                {
                    LogUpdateFailure(root, ex);
                    try
                    {
                        LaunchApp(Path.Combine(root, "app"), args);
                        if (automatic)
                            return 1;
                    }
                    catch (Exception restartError) { LogUpdateFailure(root, restartError); }
                }
                MessageBox.Show("Не удалось установить или запустить приложение.\n\n" + ex.Message,
                    Product, MessageBoxButtons.OK, MessageBoxIcon.Error);
                return 1;
            }
        }

        private static void LaunchApp(string app, string[] args)
        {
            using (Process.Start(new ProcessStartInfo(Path.Combine(app, Product + ".exe"))
            {
                WorkingDirectory = app,
                Arguments = RelaunchArguments(args),
                UseShellExecute = false,
                CreateNoWindow = true
            }))
            { }
        }

        private static void LogUpdateFailure(string root, Exception error)
        {
            try
            {
                using (var identity = WindowsIdentity.GetCurrent())
                {
                    var data = Path.Combine(root, "data", identity.User.Value);
                    Directory.CreateDirectory(data);
                    File.AppendAllText(Path.Combine(data, "pilot.log"),
                        "[" + DateTimeOffset.Now.ToString("O") + "] Setup: " + error + Environment.NewLine);
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }

        private static string RelaunchArguments(string[] args)
        {
            var result = "";
            for (var index = 2; index < args.Length; index++)
                if (args[index] == "--tray" || args[index] == "--resume" || args[index] == "--proxy")
                    result += " " + args[index];
            return result.TrimStart();
        }

        private static void Install(string root, string app, ref bool relaunchOnFailure)
        {
            var executable = Path.Combine(app, Product + ".exe");
            var version = Assembly.GetExecutingAssembly().GetName().Version;
            var installed = File.Exists(executable);
            var upgrade = false;
            if (installed)
            {
                RejectLink(executable);
                var file = FileVersionInfo.GetVersionInfo(executable);
                var installedVersion = new Version(file.FileMajorPart, file.FileMinorPart, file.FileBuildPart, file.FilePrivatePart);
                if (installedVersion > version)
                    return;
                upgrade = installedVersion < version;
                if (!upgrade && AppIsOpen())
                    return;
            }

            using (var payload = Assembly.GetExecutingAssembly().GetManifestResourceStream(PayloadName))
            {
                if (payload == null)
                    throw new InvalidDataException("В установщике отсутствуют файлы приложения.");
                string checksum;
                using (var sha = SHA256.Create())
                    checksum = BitConverter.ToString(sha.ComputeHash(payload));
                var fingerprint = Path.Combine(app, "payload.sha256");
                if (installed && File.Exists(fingerprint) && File.ReadAllText(fingerprint) == checksum)
                    return;

                payload.Position = 0;
                var stage = Path.Combine(root, "app-new-" + Guid.NewGuid().ToString("N"));
                var backup = Path.Combine(root, "app-previous");
                Directory.CreateDirectory(stage);
                try
                {
                    RejectLink(backup);
                    Unpack(payload, stage);
                    if (!File.Exists(Path.Combine(stage, Product + ".exe")) ||
                        !File.Exists(Path.Combine(stage, InstallationRegistration.UninstallerName)))
                        throw new InvalidDataException("Установщик повреждён.");
                    File.WriteAllText(Path.Combine(stage, "payload.sha256"), checksum);

                    if (upgrade && RequestAppExit())
                        relaunchOnFailure = true;

                    if (Directory.Exists(backup))
                    {
                        if (!Directory.Exists(app))
                            Directory.Move(backup, app);
                        else
                            Directory.Delete(backup, true);
                    }
                    if (Directory.Exists(app))
                        MoveAfterExit(app, backup);
                    try { Directory.Move(stage, app); }
                    catch
                    {
                        if (Directory.Exists(backup) && !Directory.Exists(app))
                            Directory.Move(backup, app);
                        throw;
                    }
                    TryDelete(backup);
                }
                finally
                {
                    TryDelete(stage);
                }
            }
        }

        private static bool AppIsOpen()
        {
            Mutex mutex;
            if (!Mutex.TryOpenExisting(AppMutex, out mutex))
                return false;
            using (mutex)
                return true;
        }

        private static bool RequestAppExit()
        {
            if (!Mutex.TryOpenExisting(AppMutex, out var instance))
                return false;

            using (instance)
            {
                if (WaitForMutex(instance, TimeSpan.Zero))
                {
                    instance.ReleaseMutex();
                    return false;
                }

                if (!EventWaitHandle.TryOpenExisting(ExitEvent, out var request))
                    throw new InvalidOperationException("Не удалось открыть запрос выхода Zapret_app_Pff. Закройте приложение и повторите установку.");
                using (request)
                    request.Set();

                if (!WaitForMutex(instance, TimeSpan.FromSeconds(25)))
                    throw new InvalidOperationException("Zapret_app_Pff ещё завершает работу. Повторите установку.");
                instance.ReleaseMutex();
                return true;
            }
        }

        private static bool WaitForMutex(Mutex mutex, TimeSpan timeout)
        {
            try { return mutex.WaitOne(timeout); }
            catch (AbandonedMutexException) { return true; }
        }

        private static void MoveAfterExit(string source, string destination)
        {
            for (var attempt = 0; ; attempt++)
            {
                try
                {
                    Directory.Move(source, destination);
                    return;
                }
                catch (Exception ex) when (attempt < 8 && (ex is IOException || ex is UnauthorizedAccessException))
                {
                    Thread.Sleep(250);
                }
            }
        }

        private static void Unpack(Stream payload, string stage)
        {
            var prefix = stage + Path.DirectorySeparatorChar;
            using (var archive = new ZipArchive(payload, ZipArchiveMode.Read))
            {
                foreach (var file in archive.Entries)
                {
                    var name = file.FullName.Replace('/', Path.DirectorySeparatorChar);
                    var path = Path.GetFullPath(Path.Combine(stage, name));
                    if (!path.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) || name.IndexOf(':') >= 0)
                        throw new InvalidDataException("В архиве установщика обнаружен некорректный путь.");
                    if (file.Name.Length == 0)
                    {
                        Directory.CreateDirectory(path);
                        continue;
                    }

                    Directory.CreateDirectory(Path.GetDirectoryName(path));
                    using (var from = file.Open())
                    using (var to = new FileStream(path, FileMode.CreateNew))
                        from.CopyTo(to);
                }
            }
        }

        private static void RejectLink(string path)
        {
            if ((File.Exists(path) || Directory.Exists(path)) &&
                (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
                throw new IOException("В каталоге установки обнаружена ссылка.");
        }

        private static void TryDelete(string path)
        {
            if (!Directory.Exists(path))
                return;
            try { Directory.Delete(path, true); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }
}

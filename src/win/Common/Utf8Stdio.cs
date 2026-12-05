using System;
using System.IO;
using System.Text;

namespace QuietComputerUse.Common
{
    public static class Utf8Stdio
    {
        private static readonly object SyncOut = new object();
        private static readonly object SyncErr = new object();
        private static readonly StreamReader InReader;
        private static readonly StreamWriter OutWriter;
        private static readonly StreamWriter ErrWriter;

        static Utf8Stdio()
        {
            UTF8Encoding utf8NoBom = new UTF8Encoding(false);
            InReader = new StreamReader(Console.OpenStandardInput(), utf8NoBom, false, 4096);
            OutWriter = new StreamWriter(Console.OpenStandardOutput(), utf8NoBom, 4096);
            OutWriter.NewLine = "\n";
            OutWriter.AutoFlush = true;
            ErrWriter = new StreamWriter(Console.OpenStandardError(), utf8NoBom, 4096);
            ErrWriter.NewLine = "\n";
            ErrWriter.AutoFlush = true;
        }

        public static string ReadLine()
        {
            return InReader.ReadLine();
        }

        public static void WriteOutLine(string line)
        {
            lock (SyncOut)
            {
                OutWriter.WriteLine(line ?? string.Empty);
                OutWriter.Flush();
            }
        }

        public static void WriteErrLine(string line)
        {
            lock (SyncErr)
            {
                ErrWriter.WriteLine(line ?? string.Empty);
                ErrWriter.Flush();
            }
        }
    }
}

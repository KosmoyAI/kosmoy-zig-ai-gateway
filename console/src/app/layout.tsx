import type { Metadata } from "next";
import type { ReactNode } from "react";
import { Geist, Geist_Mono } from "next/font/google";
import { connection } from "next/server";
import "./globals.css";
import { AuthProvider } from "@/components/providers/AuthProvider";
import { AuthGate } from "@/components/auth/AuthGate";
import { AppShell } from "@/components/ui/AppShell";

const geistSans = Geist({
  variable: "--font-geist-sans",
  subsets: ["latin"],
});

const geistMono = Geist_Mono({
  variable: "--font-geist-mono",
  subsets: ["latin"],
});

export const metadata: Metadata = {
  title: "Kosmoy Zig AI Gateway",
  description: "Management console for the Kosmoy Zig AI Gateway.",
};

export default async function RootLayout({ children }: { children: ReactNode }) {
  // Render per request: the Content-Security-Policy from src/proxy.ts carries
  // a fresh nonce, which Next.js stamps on its scripts only at request time.
  await connection();
  return (
    <html
      lang="en"
      className={`${geistSans.variable} ${geistMono.variable} h-full antialiased`}
    >
      <body className="min-h-full">
        <AuthProvider>
          <AuthGate />
          <AppShell>{children}</AppShell>
        </AuthProvider>
      </body>
    </html>
  );
}

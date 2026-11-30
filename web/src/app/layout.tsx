import type { Metadata } from "next";
import { Tajawal } from "next/font/google";
import { withBasePath } from "@/lib/base-path";
import "./globals.css";
import "./sama-visual-refresh.css";
import "./sama-visual-refresh-v2.css";
import "./sama-3d-icons.css";
import "./sama-simple-experience.css";
import { PwaRegister } from "@/components/PwaRegister";

const tajawal = Tajawal({
  subsets: ["arabic", "latin"],
  weight: ["400", "500", "700", "800"],
  display: "swap",
});

const basePath = process.env.NEXT_PUBLIC_BASE_PATH ?? "";

export const metadata: Metadata = {
  title: "Sama Business | سما للأعمال",
  description: "نظام محاسبي سحابي متعدد الشركات والعملات",
  manifest: withBasePath("/manifest.webmanifest", basePath),
  icons: {
    icon: withBasePath("/icons/sama-icon.svg", basePath),
    shortcut: withBasePath("/icons/sama-icon.svg", basePath),
    apple: withBasePath("/icons/sama-icon.svg", basePath),
  },
  applicationName: "Sama Business",
  appleWebApp: { capable: true, title: "Sama Business", statusBarStyle: "default" },
};

export default function RootLayout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="ar" dir="rtl" className={tajawal.className}>
      <head><link rel="preconnect" href="https://fonts.googleapis.com" /><link rel="preconnect" href="https://fonts.gstatic.com" crossOrigin="anonymous" /><link href="https://fonts.googleapis.com/css2?family=IBM+Plex+Sans+Arabic:wght@400;500;600;700&family=Inter:wght@400;500;600;700&display=swap" rel="stylesheet" /></head><body className="antialiased min-h-screen">{children}<PwaRegister /></body>
    </html>
  );
}

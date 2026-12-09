import type { Metadata } from "next";
import "./globals.css";
import "./custom.css";

export const metadata: Metadata = {
  title: "Web Design Starter",
  description: "RxCode Design Studio Web starter template",
};

export default function RootLayout({
  children,
}: Readonly<{
  children: React.ReactNode;
}>) {
  return (
    <html lang="en">
      <body className="min-h-screen antialiased">{children}</body>
    </html>
  );
}

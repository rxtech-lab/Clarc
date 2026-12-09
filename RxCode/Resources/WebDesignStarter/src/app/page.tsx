import Image from "next/image";
import { StarterInteractiveCard } from "@/components/StarterInteractiveCard";

export default function HomePage() {
  return (
    <main
      data-rxcode-id="home-main"
      className="mx-auto flex min-h-screen max-w-3xl flex-col justify-center gap-8 px-6 py-16"
    >
      <header data-rxcode-id="home-header" className="flex items-center gap-4">
        <Image
          src="/starter-mark.svg"
          alt="Starter mark"
          width={40}
          height={40}
          className="rounded-xl"
        />
        <div>
          <p className="text-xs font-semibold uppercase tracking-widest text-slate-500">
            Design Studio · Web
          </p>
          <h1
            data-rxcode-id="home-title"
            className="text-3xl font-bold tracking-tight text-slate-950"
          >
            Untitled Web Design
          </h1>
        </div>
      </header>

      <StarterInteractiveCard />
    </main>
  );
}

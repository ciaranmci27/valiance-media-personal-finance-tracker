"use client";
import { CircleAlert } from "lucide-react";
import { Button } from "@/components/ui/button";

/**
 * A card whose read failed says so, with a way to try again, instead of an
 * empty state or a $0 that reads as "nothing here".
 */
export function ReadFailed({
  what,
  error,
  onRetry,
}: {
  /** What did not load, as the sentence's subject: "Cash flow". */
  what: string;
  error: string;
  onRetry: () => unknown;
}) {
  return (
    <div
      role="alert"
      className="flex h-full min-h-[160px] flex-col items-center justify-center text-center"
    >
      <CircleAlert size={22} aria-hidden="true" className="mb-3 text-warning" />
      <p className="text-sm font-medium">{what} did not load</p>
      <p className="mt-1 line-clamp-2 max-w-[260px] text-xs leading-relaxed text-muted-foreground">
        {error}
      </p>
      <Button
        variant="outline"
        size="sm"
        className="mt-4"
        onClick={() => void onRetry()}
      >
        Try again
      </Button>
    </div>
  );
}

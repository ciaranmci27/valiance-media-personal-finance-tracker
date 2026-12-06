"use client";

import * as React from "react";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { ArrowLeft, CircleAlert } from "lucide-react";
import {
  MobileMenuButton,
  HeaderControls,
} from "@/components/layout/page-header";
import { Button } from "@/components/ui/button";

/**
 * Shown in place of a dashboard page when one of its reads fails. A failed
 * read never renders as $0 or an empty list: the page is withheld and this
 * says so, inside the shell so the sidebar still works.
 */
export default function DashboardError({
  error,
  reset,
}: {
  error: Error & { digest?: string };
  reset: () => void;
}) {
  const router = useRouter();
  const [retrying, startRetry] = React.useTransition();

  React.useEffect(() => {
    console.error(error);
  }, [error]);

  // reset() alone only re-renders on the client; the failed reads ran on the
  // server, so refresh the route to run them again.
  const retry = () =>
    startRetry(() => {
      router.refresh();
      reset();
    });

  // In production the server hides its error text and sends only a digest,
  // which matches the server log line.
  const detail =
    process.env.NODE_ENV !== "production" || !error.digest
      ? error.message
      : `Reference ${error.digest}`;

  return (
    <div className="space-y-6">
      <div className="flex items-center gap-3">
        <MobileMenuButton />
        <HeaderControls className="ml-auto" />
      </div>
      <div
        role="alert"
        className="glass-card rounded-2xl p-8 max-w-md mx-auto text-center space-y-4"
      >
        <div className="mx-auto flex h-11 w-11 items-center justify-center rounded-xl bg-warning/10">
          <CircleAlert className="h-5 w-5 text-warning" aria-hidden="true" />
        </div>
        <div className="space-y-1">
          <h1 className="font-semibold text-foreground">
            This page did not load
          </h1>
          <p className="text-sm text-muted-foreground">
            Nothing is shown rather than numbers that could be wrong.
          </p>
          {detail && (
            <p className="line-clamp-3 break-words text-xs leading-relaxed text-muted-foreground">
              {detail}
            </p>
          )}
        </div>
        <div className="flex flex-wrap items-center justify-center gap-2">
          <Button
            variant="outline"
            size="sm"
            loading={retrying}
            onClick={retry}
          >
            Try again
          </Button>
          <Button asChild variant="ghost" size="sm">
            <Link href="/">
              <ArrowLeft aria-hidden="true" />
              Dashboard
            </Link>
          </Button>
        </div>
      </div>
    </div>
  );
}

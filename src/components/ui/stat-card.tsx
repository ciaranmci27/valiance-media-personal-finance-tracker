"use client";

import * as React from "react";
import { cn, formatCurrency, formatPercentage } from "@/lib/utils";
import { TrendingUp, TrendingDown, Minus } from "lucide-react";
import { useMaskedHover, getMaskedValue } from "@/components/ui/masked-value";
import { Skeleton } from "@/components/ui/skeleton";

interface StatCardProps {
  title: string;
  value: number;
  previousValue?: number;
  format?: "currency" | "number" | "percentage";
  icon?: React.ReactNode;
  className?: string;
  trend?: "up" | "down" | "neutral";
  /** When true, inverts trend colors: decrease = success (green), increase = error (red) */
  invertTrend?: boolean;
  /** Quiet line under the value, shown when there is no previous value to compare against. */
  subtitle?: React.ReactNode;
  /** The figure is not known yet: hold its place instead of printing a zero. */
  loading?: boolean;
  /** The figure could not be read: say so instead of printing a zero. The subtitle says why. */
  unavailable?: boolean;
}

export function StatCard({
  title,
  value,
  previousValue,
  format = "currency",
  icon,
  className,
  trend: forcedTrend,
  invertTrend = false,
  subtitle,
  loading = false,
  unavailable = false,
}: StatCardProps) {
  const { isHidden, isRevealed, showValue, hoverProps } = useMaskedHover();

  const formattedValue = React.useMemo(() => {
    switch (format) {
      case "currency":
        return formatCurrency(value);
      case "percentage":
        return `${value.toFixed(1)}%`;
      default:
        return value.toLocaleString();
    }
  }, [value, format]);

  const percentageChange = React.useMemo(() => {
    if (previousValue === undefined || previousValue === 0) return null;
    return ((value - previousValue) / Math.abs(previousValue)) * 100;
  }, [value, previousValue]);

  const trend =
    forcedTrend ??
    (percentageChange !== null
      ? percentageChange > 0
        ? "up"
        : percentageChange < 0
          ? "down"
          : "neutral"
      : "neutral");

  const TrendIcon =
    trend === "up" ? TrendingUp : trend === "down" ? TrendingDown : Minus;
  // When invertTrend is true, flip the colors (for expenses: decrease = good, increase = bad)
  const trendColor = invertTrend
    ? trend === "up"
      ? "text-error"
      : trend === "down"
        ? "text-success"
        : "text-muted-foreground"
    : trend === "up"
      ? "text-success"
      : trend === "down"
        ? "text-error"
        : "text-muted-foreground";

  // Get masked display values
  const displayValue = getMaskedValue(formattedValue, isHidden, isRevealed);
  const displayPercentage =
    percentageChange !== null
      ? getMaskedValue(
          formatPercentage(Math.abs(percentageChange)),
          isHidden,
          isRevealed,
        )
      : null;

  return (
    <div
      className={cn(
        // A container query root: in a dense row the figure steps down and the
        // icon steps out, so seven cards can share one line without clipping.
        "glass-card rounded-xl p-4 lg:p-5 transition-opacity @container",
        isHidden && "cursor-default",
        className,
      )}
      aria-busy={loading || undefined}
      {...hoverProps}
    >
      <div className="flex items-start justify-between">
        <div>
          <p className="text-xs lg:text-sm text-zinc-500 font-medium">
            {title}
          </p>
          {loading ? (
            // Same box as the figure, so the card does not move when it lands.
            <>
              <Skeleton className="mt-0.5 h-6 w-28 lg:h-[30px] @max-[220px]:h-5!" />
              <span className="sr-only">Loading {title}</span>
            </>
          ) : unavailable ? (
            <p className="text-2xl lg:text-3xl @max-[220px]:text-xl! font-bold tracking-tight leading-none mt-0.5 text-muted-foreground">
              Unavailable
            </p>
          ) : (
            <p
              className={cn(
                "text-2xl lg:text-3xl @max-[220px]:text-xl! font-bold tracking-tight leading-none mt-0.5 currency",
                // Neutralize color when hidden to not reveal positive/negative
                isHidden && !isRevealed
                  ? "text-foreground"
                  : value < 0
                    ? "text-error"
                    : "text-foreground",
              )}
            >
              {displayValue}
            </p>
          )}
        </div>
        {icon && (
          <div className="hidden min-[440px]:grid @max-[190px]:hidden! w-8 h-8 lg:w-9 lg:h-9 rounded-lg place-items-center bg-[rgba(var(--ink),0.06)] text-muted-foreground shadow-[inset_0_0_0_1px_rgba(var(--ink),0.06)]">
            {icon}
          </div>
        )}
      </div>

      {loading && <Skeleton className="mt-3.5 h-4 w-24" />}
      {!loading && !unavailable && percentageChange !== null && (
        <div className="mt-3.5 flex items-center gap-2">
          <div
            className={cn(
              "flex items-center gap-1 text-xs font-medium",
              // When hidden (and not revealed by hover), always show neutral styling
              isHidden && !isRevealed
                ? "text-muted-foreground"
                : invertTrend
                  ? // Inverted: up = bad (red), down = good (green)
                    trend === "up"
                    ? "text-error"
                    : trend === "down"
                      ? "text-success"
                      : "text-muted-foreground"
                  : // Normal: up = good (green), down = bad (red)
                    trend === "up"
                    ? "text-success"
                    : trend === "down"
                      ? "text-error"
                      : "text-muted-foreground",
            )}
          >
            {/* When hidden, always show neutral Minus icon */}
            {isHidden && !isRevealed ? (
              <Minus className="h-3 w-3" />
            ) : (
              <TrendIcon className="h-3 w-3" />
            )}
            <span>{displayPercentage}</span>
          </div>
          <span className="text-xs text-zinc-500">vs last month</span>
        </div>
      )}
      {!loading && (unavailable || percentageChange === null) && subtitle && (
        <p className="mt-3.5 text-xs text-zinc-500">{subtitle}</p>
      )}
    </div>
  );
}

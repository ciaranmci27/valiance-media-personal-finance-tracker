/**
 * The rows of a Supabase read, or a thrown Error naming the read that failed.
 *
 * A failed read must never reach a page as an empty list: that shows as $0 or
 * "nothing here" when the truth is unknown. Throwing hands the request to the
 * dashboard error boundary instead. Only a successful read with no data
 * becomes an empty list.
 */
export function readRows<T>(
  what: string,
  result: { data: T[] | null; error: { message: string } | null },
): T[] {
  if (result.error) {
    throw new Error(`${what} did not load: ${result.error.message}`);
  }
  return result.data ?? [];
}

/** Shared username rules (browser + server). The database enforces the same rules. */
export const USERNAME_PATTERN = /^[A-Za-z0-9_]{3,20}$/;
export const USERNAME_FORMAT_MESSAGE =
  "Username must be 3-20 characters using letters, numbers, or underscores.";
export const USERNAME_TAKEN_TITLE = "Username unavailable";
export const USERNAME_TAKEN_MESSAGE = "Username already in use. Try another one.";

/** Canonical form used for comparisons: Emmy, emmy and EMMY are the same name. */
export function normalizeUsername(value: string): string {
  return value.trim().toLowerCase();
}

export function usernameFormatProblem(value: string): string | null {
  return USERNAME_PATTERN.test(value.trim()) ? null : USERNAME_FORMAT_MESSAGE;
}

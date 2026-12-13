import { execFileSync } from "node:child_process";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

let piPackage: string | undefined;
export async function installedPiModule(path: string) {
  piPackage ??= join(
    execFileSync("npm", ["root", "-g"], {
      encoding: "utf8",
      timeout: 10_000,
    }).trim(),
    "@earendil-works/pi-coding-agent",
  );
  return import(pathToFileURL(join(piPackage, path)).href);
}

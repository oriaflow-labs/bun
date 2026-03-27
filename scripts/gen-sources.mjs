#!/usr/bin/env node
/**
 * Generates cmake/sources/*.txt files without requiring Bun.
 * Compatible with Node.js 16+. Replaces glob-sources.mjs for bootstrapping.
 *
 * Usage: node scripts/gen-sources.mjs
 */
import { readdirSync, statSync, mkdirSync, writeFileSync, readFileSync } from "fs";
import { join, relative, resolve, extname, basename } from "path";
import { fileURLToPath } from "url";

const root = resolve(fileURLToPath(import.meta.url), "../..");
const sourcesDir = join(root, "cmake", "sources");
mkdirSync(sourcesDir, { recursive: true });

function matchGlob(filePath, pattern) {
  // Convert glob pattern to regex
  // Handles: *, **, ?, {a,b,c}, and extensions like *.{ts,tsx}
  const escapedPattern = pattern
    .replace(/[.+^${}()|[\]\\]/g, (c) => {
      // Don't escape { } yet - handle brace expansion first
      if (c === "{" || c === "}") return c;
      return "\\" + c;
    });

  // Handle brace expansion {a,b,c}
  function expandBraces(p) {
    const match = p.match(/\{([^{}]+)\}/);
    if (!match) return [p];
    const options = match[1].split(",");
    const prefix = p.slice(0, match.index);
    const suffix = p.slice(match.index + match[0].length);
    return options.flatMap(opt => expandBraces(prefix + opt + suffix));
  }

  const patterns = expandBraces(escapedPattern);

  return patterns.some(p => {
    const regexStr = p
      .replace(/\*\*/g, "@@GLOBSTAR@@")
      .replace(/\*/g, "[^/]*")
      .replace(/@@GLOBSTAR@@/g, ".*")
      .replace(/\?/g, "[^/]")
      .replace(/\{/g, "(") // shouldn't reach here but just in case
      .replace(/\}/g, ")");
    const regex = new RegExp("^" + regexStr + "$");
    return regex.test(filePath);
  });
}

function walkDir(dir, base = dir) {
  const results = [];
  let entries;
  try {
    entries = readdirSync(dir);
  } catch {
    return results;
  }
  for (const entry of entries) {
    const full = join(dir, entry);
    let stat;
    try {
      stat = statSync(full);
    } catch {
      continue;
    }
    if (stat.isDirectory()) {
      results.push(...walkDir(full, base));
    } else {
      results.push(relative(base, full).replace(/\\/g, "/"));
    }
  }
  return results;
}

function globSources(patterns, excludes = []) {
  // Determine base dirs from patterns (before any wildcard)
  const baseDirs = new Set();
  for (const pattern of patterns) {
    const parts = pattern.split("/");
    let base = root;
    for (const part of parts) {
      if (part.includes("*") || part.includes("?") || part.includes("{")) break;
      base = join(base, part);
    }
    baseDirs.add(base);
  }

  const allFiles = new Set();
  for (const baseDir of baseDirs) {
    const files = walkDir(baseDir, root);
    for (const f of files) {
      allFiles.add(f);
    }
  }

  const matched = [];
  for (const file of allFiles) {
    const normalFile = file.replace(/\\/g, "/");
    if (excludes.some(ex => normalFile === ex.replace(/\\/g, "/"))) continue;
    if (patterns.some(p => matchGlob(normalFile, p))) {
      matched.push(normalFile);
    }
  }

  return matched.sort((a, b) => a.localeCompare(b));
}

const sourcesJson = JSON.parse(readFileSync(join(root, "cmake", "Sources.json"), "utf8"));

let total = 0;
for (const entry of sourcesJson) {
  const files = globSources(entry.paths, entry.exclude ?? []);
  const content = files.join("\n") + (files.length ? "\n" : "");
  writeFileSync(join(sourcesDir, entry.output), content);
  console.log(`  ${entry.output}: ${files.length} files`);
  total += files.length;
}

console.log(`\nTotal: ${total} source files written to cmake/sources/`);

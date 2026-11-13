// Draws random clarify asks with Hermes's own ClarifyPrompt and prints one
// JSON line per case: the request, the width, what a reader must recover, and
// the screen. Run through ../hermes-clarify-corpus.sh, which bundles this file
// against the installed Hermes.
import { PassThrough } from 'stream'

import { Box, renderSync } from '@hermes/ink'
import { stripAnsi } from '@hermes/shared/ansi'
import React from 'react'

import { ClarifyPrompt } from 'hermes-ui/components/prompts.js'
import { DEFAULT_THEME } from 'hermes-ui/theme.js'

interface Question {
  question: string
  choices: string[] | null
  multiSelect: boolean
}

interface Case {
  cols: number
  questions: Question[]
  answers: Record<string, string>
}

// mulberry32: a seed gives the same corpus on every machine.
function rng(seed: number): () => number {
  let a = seed >>> 0
  return () => {
    a = (a + 0x6d2b79f5) >>> 0
    let t = a
    t = Math.imul(t ^ (t >>> 15), t | 1)
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
}

const WORDS = (
  'Voy a registrar en Finanzas un solo gasto Costco vasos de café cápsulas galletas para clientas Importe ' +
  'categoría Material pagado efectivo proveedor con la foto del ticket adjunta Una vez enviado API no permite ' +
  'editarlo ni borrarlo solo desde Admin which branch should run before the merge deploy staging production ' +
  'canary release name colour prefer keep or drop it the and of to'
).split(' ')

// Tokens that look like the ask's own furniture once a wrap puts them at the
// start of a row.
const TRICKY = [
  '·', '▸', '✓', '>', '1.', '2.', '3)', '[x]', '[ ]', '1/2 answered', 'ask 2 questions', '→', '«Costco:', 'clientas».',
  '49,47 €', '08/11/2026', '(supplies),', '¿Lo envío?', '🔐', '✅', '漢字テスト', 'Other (type your answer)', '--amount', '-m',
  'https://example.com/a/very/long/path/that/never/fits/on/one/narrow/phone/row/at/all', 'nails-api', 'x'
]

function pick<T>(r: () => number, items: readonly T[]): T {
  return items[Math.floor(r() * items.length)]!
}

function sentence(r: () => number, min: number, max: number, newlines: boolean): string {
  const count = min + Math.floor(r() * (max - min + 1))
  let out = ''
  for (let i = 0; i < count; i++) {
    const word = r() < 0.15 ? pick(r, TRICKY) : pick(r, WORDS)
    if (i > 0) {
      const gap = r()
      if (newlines && gap < 0.03) {
        out += '\n\n'
      } else if (newlines && gap < 0.07) {
        out += '\n'
      } else if (newlines && gap < 0.09) {
        out += '\n- '
      } else if (gap < 0.11) {
        out += '  '
      } else {
        out += ' '
      }
    }
    out += word
  }
  return out
}

function makeCase(r: () => number): Case {
  const cols = 24 + Math.floor(r() * 117)
  const count = 1 + Math.floor(r() * (r() < 0.6 ? 1 : 4))
  const questions: Question[] = []
  for (let i = 0; i < count; i++) {
    const long = r() < 0.4
    const open = r() < 0.15
    const choiceCount = 1 + Math.floor(r() * 5)
    const choices = open
      ? null
      : Array.from({ length: choiceCount }, (_, ci) => {
          const label = sentence(r, 1, r() < 0.25 ? 14 : 4, false)
          return ci === 0 && r() < 0.5 ? `${label} (Recommended)` : label
        })
    questions.push({
      question: sentence(r, 2, long ? 70 : 12, r() < 0.3),
      choices,
      multiSelect: !open && r() < 0.2
    })
  }
  // Hermes moves to the first unanswered question; keep at least one open.
  const answers: Record<string, string> = {}
  const open = Math.floor(r() * count)
  for (let i = 0; i < open; i++) {
    if (r() < 0.8) {
      answers[`q${i}`] = sentence(r, 1, 6, false)
    }
  }
  return { cols, questions, answers }
}

function render(c: Case): string {
  const stdout = new PassThrough()
  const stdin = new PassThrough()
  const stderr = new PassThrough()
  let output = ''
  Object.assign(stdout, { columns: c.cols, isTTY: false, rows: 400 })
  Object.assign(stdin, { isTTY: true, setRawMode: () => {}, ref: () => {}, unref: () => {} })
  Object.assign(stderr, { isTTY: false })
  stdout.on('data', (chunk: { toString(): string }) => {
    output += chunk.toString()
  })
  const req = {
    requestId: 'corpus',
    questions: c.questions.map((q, i) => ({ ...q, qid: `q${i}` })),
    answers: c.answers
  }
  // The same padding the TUI's PromptCell puts around every prompt.
  const instance = renderSync(
    React.createElement(
      Box,
      { flexDirection: 'column', paddingX: 1, width: c.cols },
      React.createElement(ClarifyPrompt, {
        cols: c.cols,
        onCancel: () => {},
        onQuestionAnswer: () => {},
        req,
        t: DEFAULT_THEME
      })
    ),
    {
      patchConsole: false,
      stderr: stderr as NodeJS.WriteStream,
      stdin: stdin as NodeJS.ReadStream,
      stdout: stdout as NodeJS.WriteStream
    }
  )
  instance.unmount()
  instance.cleanup()
  const rows: string[] = stripAnsi(output).split('\n').map((row: string) => row.trimEnd())
  const first = rows.findIndex((row: string) => row.trim() !== '')
  let last = rows.length - 1
  while (last > first && rows[last]!.trim() === '') last--
  return rows.slice(first, last + 1).join('\n')
}

function expected(c: Case) {
  const active = c.questions.findIndex((_, i) => c.answers[`q${i}`] === undefined)
  const q = c.questions[active]!
  return {
    text: q.question,
    choices: q.choices && q.choices.length > 0 ? [...q.choices, 'Other (type your answer)'] : null,
    multi: q.multiSelect && q.choices !== null && q.choices.length > 0
  }
}

const [seedArg, countArg] = process.argv.slice(2)
const r = rng(Number(seedArg ?? 1))
const total = Number(countArg ?? 400)
for (let i = 0; i < total; i++) {
  const c = makeCase(r)
  process.stdout.write(JSON.stringify({ ...c, expect: expected(c), screen: render(c) }) + '\n')
}
process.exit(0)

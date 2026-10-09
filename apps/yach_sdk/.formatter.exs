[
  inputs: ["{mix,.formatter}.exs", "{lib,test}/**/*.{ex,exs}"],
  plugins: [Recode.FormatterPlugin],
  recode: __DIR__ |> Path.join("../../.recode.exs") |> Code.eval_file() |> elem(0)
]

[
  inputs: ["{mix,.formatter}.exs", "{lib,test}/**/*.{ex,exs}"],
  import_deps: [:ecto, :ecto_sql],
  plugins: [Recode.FormatterPlugin]
]

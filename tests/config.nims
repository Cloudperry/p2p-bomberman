switch("path", "$projectdir/../src")

when not defined(chronicles_log_level):
  switch("define", "chronicles_log_level=ERROR")

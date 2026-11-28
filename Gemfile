source "https://rubygems.org"

ruby ">= 3.4"

gem "gtk3", "~> 4.4"
gem "sqlite3", "~> 2.10"
gem "net-http", "~> 0.9"
gem "rouge", "~> 5.1"
gem "kramdown-parser-gfm", "~> 1.1"
gem "prism", ">= 1.2", "< 3"
gem "keyed_coalescer",
    git: "https://github.com/smallprimitives/keyed_coalescer.git",
    ref: "0e8e86a5a7d2a368bacf29569e5004bb3695535c"
gem "byte_batcher",
    git: "https://github.com/smallprimitives/byte_batcher.git",
    ref: "51cc4c97f7b5127c4612b6b042496aa3fd4407af"

group :test do
  gem "minitest", "~> 5.25"
end

group :development do
  gem "rubocop", "~> 1.75", require: false
end

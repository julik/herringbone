# frozen_string_literal: true

# What loading the library costs, which the autoload graph in lib/herringbone.rb is there to keep
# small. A process benchmark is judged on CPU time and peak memory, so these guard the footprint of
# a require as well as its speed.

duel_process "load: require the library", code: %(require "herringbone")

duel_process "load: eager load every file", code: %(require "herringbone"; Herringbone.eager_load!)

-- Pin Docker image name:tag refs with the digest `crane digest` reports,
-- shown as a greyed-out ghost suggestion you accept with <Tab>.
-- requires: brew install crane
return {
  {
    dir = vim.fn.stdpath("config"),
    name = "crane_digest",
    keys = {
      { "<leader>id", mode = { "n", "x" }, desc = "Crane digest (pin image)" },
    },
    cmd = "CraneDigest",
    opts = {},
    config = function(_, opts)
      require("crane_digest").setup(opts)
    end,
  },
}

defmodule Yach.Prompt.ImagesTest do
  use ExUnit.Case, async: true

  alias Sycophant.Message.Content.Image
  alias Yach.Prompt.Images

  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>

  @moduletag :tmp_dir

  test "attaches existing image files named in the text, once each", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "shot.png"), @png)
    File.mkdir_p!(Path.join(cwd, "my dir"))
    File.write!(Path.join(cwd, "my dir/photo.JPG"), @png)

    text = ~s(look at ./shot.png and "my dir/photo.JPG", then shot.png.)

    assert [
             %Image{data: data, media_type: "image/png"},
             %Image{media_type: "image/jpeg"}
           ] = Images.attached(text, cwd)

    assert Base.decode64!(data) == @png
  end

  test "ignores missing files, non-images, directories and oversized images", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "notes.txt"), "text")
    File.write!(Path.join(cwd, "big.png"), :binary.copy(<<0>>, 5 * 1024 * 1024 + 1))
    File.mkdir_p!(Path.join(cwd, "pics.png"))

    assert Images.attached("notes.txt gone.png big.png pics.png", cwd) == []
    assert Images.attached("", cwd) == []
  end

  test "read explains why a file cannot be attached", %{tmp_dir: cwd} do
    File.write!(Path.join(cwd, "notes.txt"), "text")
    File.mkdir_p!(Path.join(cwd, "pics.png"))

    assert {:error, "not an image: " <> _} = Images.read(Path.join(cwd, "notes.txt"))
    assert {:error, "not a regular file: " <> _} = Images.read(Path.join(cwd, "pics.png"))
    assert {:error, "no such file: " <> _} = Images.read(Path.join(cwd, "gone.png"))
  end

  test "part accepts a supported picture within the size limit and says why it refuses others" do
    data = Base.encode64(@png)

    assert Images.part("image/png", data) == {:ok, %Image{data: data, media_type: "image/png"}}
    assert Images.part("image/bmp", data) == {:error, "unsupported type"}
    assert Images.part("image/png", "not base64!") == {:error, "invalid base64"}

    big = Base.encode64(:binary.copy(<<0>>, 5 * 1024 * 1024 + 1))
    assert Images.part("image/png", big) == {:error, "over 5 MB"}
  end
end

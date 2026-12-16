defmodule Hyper.Http.Plugs.VerifyRequest do
  @moduledoc """
   Verify specific fields in a request body
  """

  defmodule IncompleteRequestError do
    @moduledoc """
      Error raised when a required field is missing.
    """
    defexception message: "", plug_status: 400
  end

  def init(options), do: options

  def call(conn, opts) do
    %Plug.Conn{
      request_path: path,
      method: method,
      body_params: payload
    } = conn

    case Map.get(opts[:required_fields] || %{}, {method, path}) do
      nil -> conn
      fields -> verify_request!(payload, fields)
    end

    conn
  end

  def verify_request!(params, fields) do
    missing_fields = fields -- Map.keys(params)

    if missing_fields != [] do
      raise IncompleteRequestError,
        message: "missing required field(s): #{Enum.join(missing_fields, ", ")}"
    end
  end
end
